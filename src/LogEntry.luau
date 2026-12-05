--!strict
--!optimize 2

--[=[
	LogEntry: reads the entry a log iterator has reached, as LibMP does. An enter or leave moves the thread's
	stack and reports its timer and timestamp; a timer the filter drops, or an event with SkipEvents, is passed
	over and Read returns false. An event spans 1 + 2 × its size + its comment entries, except a dependent one,
	which is unknown and spans one. A log keeps 48 bits of each tick: SetEpoch finds the top 16 bits of a
	frame's start and end from its full ticks, and Normalize puts them back, across a wrap of the 48 bits when
	start and end differ. PublishChanges hands on whether the frame or thread changed since the last step

	Return type: the LogEntry module table
	Example usage:
		LogEntry.SetEpoch(Data.CpuEpoch, Frame.TickStartCpu, Frame.LogTickStartCpu, Frame.TickEndCpu, Frame.LogTickEndCpu)
		local Reported = LogEntry.Read(Data)
--]=]

local LogData = require("./LogData")
local ThreadStack = require("./ThreadStack")

type Data = LogData.Data
type Epoch = LogData.Epoch
type ThreadStack = ThreadStack.ThreadStack

local ENTRY_SIZE = 8
local LEAVE = 0
local ENTER = 1
local LABEL = 3
local LABEL_LITERAL = 5
local EVENT = 6
local DEPENDENT_SIZE = 3

local HIGH_WORD = 2 ^ 32
local TICK_RANGE = 2 ^ 48
local TICK_HALF = 2 ^ 47
local WRAP = 2 ^ 64

local LogEntry = {}

LogEntry.ENTRY_SIZE = ENTRY_SIZE
LogEntry.LABEL = LABEL

local function TopOf(Tick: number, LogTick: number): number
	return math.floor((Tick - LogTick) / TICK_RANGE + 0.5)
end

function LogEntry.SetEpoch(Into: Epoch, TickStart: number, LogTickStart: number, TickEnd: number, LogTickEnd: number)
	local Top = TopOf(TickStart, LogTickStart)
	local EndTop = TopOf(TickEnd, LogTickEnd)
	Into.Top = Top
	Into.IsSafe = Top == EndTop
	Into.SkipsNormalization = Top == 0 and EndTop == 0
end

local function Normalize(Into: Epoch, LogTickStart: number, Tick: number): number
	if Into.SkipsNormalization then
		return Tick
	end
	if Into.IsSafe then
		return Tick + Into.Top * TICK_RANGE
	end

	local Difference = Tick - LogTickStart
	if Difference >= TICK_HALF then
		Difference -= TICK_RANGE
	elseif Difference < -TICK_HALF then
		Difference += TICK_RANGE
	end
	local Value = Into.Top * TICK_RANGE + (LogTickStart + Difference)
	return if Value < 0 then Value + WRAP else Value
end

function LogEntry.PublishChanges(self: Data)
	self.State.FrameChanged = self.PendingFrameChanged
	self.State.ThreadChanged = self.PendingThreadChanged
	self.PendingFrameChanged = false
	self.PendingThreadChanged = false
end

local function PassOver(self: Data, Index: number): boolean
	self.StepEntryCount = 1
	self.EntryIndex = Index + 1
	return false
end

@native
function LogEntry.Read(self: Data): boolean
	local Data = self.Source.Blocks.Data
	local Index = self.EntryIndex
	local At = self.LogAt + Index * ENTRY_SIZE
	local Low = buffer.readu32(Data, At)
	local High = buffer.readu32(Data, At + 4)
	local EntryType = bit32.rshift(High, 29)
	local IsEnter = EntryType == ENTER
	local IsExit = EntryType == LEAVE
	local IsScope = IsEnter or IsExit

	local TimerId = 0
	if IsScope then
		TimerId = bit32.extract(High, 16, 13)
		local Timers = self.Timers
		if Timers and buffer.readu8(Timers, TimerId) == 0 then
			return PassOver(self, Index)
		end
	end
	local IsEvent = EntryType == EVENT
	if IsEvent and self.Config.SkipEvents then
		return PassOver(self, Index)
	end

	local Stack = self.Stack :: ThreadStack
	local Locator = self.LogLocator + Index
	local Timestamp = 0
	local Previous = 0
	if IsScope then
		Timestamp = Normalize(self.Epoch, self.TickStart, Low + bit32.band(High, 0xFFFF) * HIGH_WORD)
		if IsEnter then
			Previous = ThreadStack.Enter(Stack, self.FrameId, TimerId, Locator, Timestamp)
		else
			Previous = ThreadStack.Leave(Stack, Timestamp)
		end
	end
	local IsLabel = EntryType == LABEL or EntryType == LABEL_LITERAL
	if IsLabel and self.Config.TrackScopeLabels then
		ThreadStack.AddLabel(Stack, if EntryType == LABEL then Low + bit32.band(High, 0xFFFF) * HIGH_WORD else 0)
	end

	local State = self.State
	local Count = 1
	if IsEvent then
		local Size = bit32.extract(High, 26, 2)
		local HasComment = bit32.extract(High, 28, 1)
		local IsDependent = HasComment == 1 and Size == DEPENDENT_SIZE
		if not IsDependent then
			Count = 1 + Size * 2 + HasComment
		end
		if not self.WasEvent then
			State.IsEnter = false
			State.IsExit = false
			State.IsLabel = false
			State.TimerId = 0
			State.Timestamp = 0
		end
		State.IsEvent = true
		State.IsUnknown = IsDependent
		State.EventType = if IsDependent then 0 else bit32.extract(High, 18, 8)
	else
		if self.WasEvent then
			State.IsUnknown = false
			State.IsEvent = false
			State.EventType = 0
		end
		State.ThreadStackDepth = Stack.Depth
		State.ThreadStackIsUnderflowed = Stack.IsUnderflowed
		State.ThreadStackIsOverflowed = Stack.IsOverflowed
		State.ThreadStackWasOverflowed = Stack.WasOverflowed
		State.ThreadPrevTimestamp = Previous
		State.IsEnter = IsEnter
		State.IsExit = IsExit
		State.IsLabel = IsLabel
		State.TimerId = TimerId
		State.Timestamp = Timestamp
	end

	if self.ReportCount <= 1 then
		LogEntry.PublishChanges(self)
	end
	State.EntryLocator = Locator
	State.EntryTypeRaw = EntryType
	self.WasEvent = IsEvent
	self.ReportCount += 1
	self.StepAt = At
	self.StepIndex = Index
	self.StepEntryCount = Count
	self.EntryIndex = Index + Count
	return true
end

return LogEntry
