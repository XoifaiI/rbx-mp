--!strict
--!optimize 2

--[=[
	LogWalk: moves a log iterator through its frames and their thread logs, as LibMP does. Each frame starts with
	a frame boundary step, and one more follows the last frame; a gap in absolute frame ids, or a paused frame
	skipped, makes it a stitch, which empties every stack. With EmitThreadFrameEnd each thread log ends in a
	step of its own. The config is applied when the first run starts, so the session is read then. A run that
	starts on the frame after the last run ended keeps its stacks, so a scope can open in one segment and close
	in the next; a Rewind, a failed run or SkipThreadStackResume empties them. A frame or log that cannot be
	read ends the run as a failure

	Return type: the LogWalk module table
	Example usage:
		while LogWalk.Step(Data) do print(Data.State.TimerId) end
		LogWalk.RewindTo(Data, Next.FirstFrame, Next.LastFrame)
--]=]

local Container = require("./Container")
local Descriptors = require("./Descriptors")
local LogConfig = require("./LogConfig")
local LogData = require("./LogData")
local LogEntry = require("./LogEntry")
local ThreadStack = require("./ThreadStack")

type Data = LogData.Data
type Frame = Descriptors.Frame

type Reached = "Entry" | "Notice" | "Done"

local LOG_SIZE = 24
local LOG_THREAD = 0
local LOG_ENTRIES = 4
local LOG_LOW = 8
local LOG_HIGH = 12
local LOG_REMOVED = 16
local HIGH_WORD = 2 ^ 32
local NO_LOG = LogData.NO_LOG

local LogWalk = {}

local function ResolveFrameRange(self: Data)
	local First = self.OverrideFirst or self.Config.StartFrameId or 0
	local Last = self.OverrideLast or self.Config.EndFrameId or 0
	self.FirstFrame, self.LastFrame = LogConfig.FrameRange(First, Last, self.Source)
end

local function ApplyConfig(self: Data)
	local GpuThread = self.Source.GpuThread()
	local Options = LogConfig.Options(self.Config, self.Source, GpuThread)
	ResolveFrameRange(self)
	self.GpuThread = GpuThread
	self.Threads = Options.Threads
	self.Timers = Options.Timers
	self.IsConfigApplied = true
end

local function ResetStacks(self: Data)
	self.ProcessedEnd = 0
	self.ProcessedLastAbsoluteId = 0
	for _, Stack in self.Stacks do
		ThreadStack.Reset(Stack)
	end
end

local function LeaveLog(self: Data)
	if self.LogEntryCount > 0 then
		self.Stack = nil
	end
	self.EntryIndex = 0
	self.ReportCount = 0
	self.StepAt = nil
end

function LogWalk.Rewind(self: Data, KeepStacks: boolean)
	self.State.Started = false
	self.State.Finished = false
	self.IsInLog = false
	LeaveLog(self)
	if not KeepStacks then
		ResetStacks(self)
	end
end

function LogWalk.RewindTo(self: Data, First: number, Last: number)
	self.OverrideFirst = First
	self.OverrideLast = Last
	if self.IsConfigApplied then
		ResolveFrameRange(self)
	end
	LogWalk.Rewind(self, true)
end

local function Finish(self: Data, IsFailure: boolean): Reached
	if IsFailure then
		LogWalk.Rewind(self, false)
	else
		LogWalk.Rewind(self, true)
		self.ProcessedEnd = self.FrameId
		self.ProcessedLastAbsoluteId = self.LastAbsoluteId
	end
	self.State.Finished = true
	return "Done"
end

local function Start(self: Data): boolean
	local State = self.State
	LogData.ClearState(State)
	State.Started = true
	if not self.IsConfigApplied then
		ApplyConfig(self)
	end

	if self.ProcessedEnd > 0 and (self.ProcessedEnd ~= self.FirstFrame or self.Config.SkipThreadStackResume) then
		ResetStacks(self)
	end
	self.LastAbsoluteId = self.ProcessedLastAbsoluteId
	self.ProcessedEnd = 0
	self.ProcessedLastAbsoluteId = 0

	self.FrameId = self.FirstFrame
	self.LoadedFrameId = 0
	self.Frame = nil
	self.IsStitch = false
	self.IsPostprocessed = false
	self.IsPreFinished = false
	self.PendingFrameChanged = false
	self.PendingThreadChanged = false
	self.LogIndex = 0
	self.LoadedLogIndex = NO_LOG
	self.ThreadId = 0
	self.Stack = nil
	self.IsInLog = false
	self.LogEntryCount = 0
	self.EntryIndex = 0
	self.ReportCount = 0
	self.WasEvent = false
	self.StepAt = nil
	self.StepEntryCount = 0
	return self.FirstFrame > 0 and self.LastFrame > 0 and self.FirstFrame <= self.LastFrame
end

local function MarkNotice(self: Data, IsFrameBoundary: boolean, IsStitch: boolean): Reached
	local State = self.State
	self.StepAt = nil
	self.StepEntryCount = 0
	State.IsFrameBoundary = IsFrameBoundary
	State.IsFrameStitching = IsStitch
	State.IsThreadFrameEnd = not IsFrameBoundary
	State.IsEnter = false
	State.IsExit = false
	State.IsLabel = false
	State.IsEvent = false
	State.IsUnknown = false
	return "Notice"
end

local function MarkThreadFrameEnd(self: Data, Frame: Frame): Reached
	local State = self.State
	self.IsThreadFrameEndSent = true
	State.Timestamp = if State.IsGpuThread then Frame.TickEndGpu else Frame.TickEndCpu
	LogEntry.PublishChanges(self)
	return MarkNotice(self, false, false)
end

local function MarkLastBoundary(self: Data, Last: Frame): Reached
	self.IsPreFinished = true
	self.State.FrameId = self.FrameId
	self.State.Timestamp = Last.TickEndCpu
	self.State.TimestampGpu = Last.TickEndGpu
	return MarkNotice(self, true, false)
end

local function LoadFrame(self: Data): Reached?
	self.LoadedFrameId = self.FrameId
	self.IsPostprocessed = false
	local Frame = self.Source.Frame(self.FrameId)
	if not Frame then
		return Finish(self, true)
	end

	local Config = self.Config
	self.Frame = Frame
	self.PendingFrameChanged = true
	if not Config.SkipTimestampNormalization then
		LogEntry.SetEpoch(
			self.CpuEpoch,
			Frame.TickStartCpu,
			Frame.LogTickStartCpu,
			Frame.TickEndCpu,
			Frame.LogTickEndCpu
		)
		LogEntry.SetEpoch(
			self.GpuEpoch,
			Frame.TickStartGpu,
			Frame.LogTickStartGpu,
			Frame.TickEndGpu,
			Frame.LogTickEndGpu
		)
	end
	local IsDropped = self.LastAbsoluteId > 0 and Frame.AbsoluteId ~= self.LastAbsoluteId + 1
	local IsPausedSkip = Frame.IsPaused and Config.SkipPausedFrames == true
	self.IsStitch = IsDropped or IsPausedSkip
	self.LastAbsoluteId = Frame.AbsoluteId

	local State = self.State
	State.FrameId = self.FrameId
	State.FrameAbsoluteId = Frame.AbsoluteId
	if Config.SkipFrameBoundaries then
		return nil
	end
	State.Timestamp = Frame.TickStartCpu
	State.TimestampGpu = Frame.TickStartGpu
	return MarkNotice(self, true, self.IsStitch)
end

local function PrepareFrame(self: Data, Frame: Frame): boolean
	self.IsPostprocessed = true
	if self.IsStitch then
		ResetStacks(self)
	end
	if not self.Config.SkipThreadStackDepthSync then
		for _, Stack in self.Stacks do
			ThreadStack.SyncDepth(Stack)
		end
	end
	if Frame.IsPaused and self.Config.SkipPausedFrames then
		return false
	end

	for ThreadId, Stack in self.Stacks do
		if Stack.Depth > 0 then
			ThreadStack.MarkFrameStart(
				Stack,
				if ThreadId == self.GpuThread then Frame.TickStartGpu else Frame.TickStartCpu
			)
		end
	end
	return true
end

local function IsLogSkipped(self: Data, Log: number, ThreadId: number, Entries: number): boolean
	local Threads = self.Threads
	return (Entries == 0 and not self.Config.EmitThreadFrameEnd)
		or buffer.readu8(self.Source.Blocks.Data, Log + LOG_REMOVED) ~= 0
		or (Threads ~= nil and not Threads[ThreadId])
end

local function LoadLog(self: Data, Frame: Frame): Reached?
	local Data = self.Source.Blocks.Data
	local Log = Frame.LogsAt + self.LogIndex * LOG_SIZE
	local ThreadId = buffer.readu32(Data, Log + LOG_THREAD)
	local Entries = buffer.readu32(Data, Log + LOG_ENTRIES)
	self.ThreadId = ThreadId
	if IsLogSkipped(self, Log, ThreadId, Entries) then
		self.LogIndex += 1
		return nil
	end

	local Low = buffer.readu32(Data, Log + LOG_LOW)
	local High = buffer.readu32(Data, Log + LOG_HIGH)
	local LogAt = if Entries > 0
		then Container.Locate(self.Source.Blocks, Low, High, Entries * LogEntry.ENTRY_SIZE)
		else 0
	if not LogAt then
		return Finish(self, true)
	end

	local Stack = self.Stacks[ThreadId]
	if not Stack then
		Stack = ThreadStack.New()
		self.Stacks[ThreadId] = Stack
	end
	local IsGpu = ThreadId == self.GpuThread
	self.LoadedLogIndex = self.LogIndex
	self.LogAt = LogAt
	self.LogLocator = Low + High * HIGH_WORD
	self.LogEntryCount = Entries
	self.Stack = Stack
	self.IsThreadFrameEndSent = false
	self.PendingThreadChanged = true
	self.TickStart = if IsGpu then Frame.LogTickStartGpu else Frame.LogTickStartCpu
	self.Epoch = if self.Config.SkipTimestampNormalization
		then LogData.UNNORMALIZED
		elseif IsGpu then self.GpuEpoch
		else self.CpuEpoch

	local State = self.State
	State.ThreadStackDepth = Stack.Depth
	State.ThreadStackIsUnderflowed = Stack.IsUnderflowed
	State.ThreadStackIsOverflowed = Stack.IsOverflowed
	State.ThreadStackWasOverflowed = Stack.WasOverflowed
	State.ThreadPrevTimestamp = Stack.PrevTimestamp
	State.ThreadId = ThreadId
	State.IsGpuThread = IsGpu
	State.IsFrameBoundary = false
	State.IsFrameStitching = false
	State.IsThreadFrameEnd = false
	State.TimestampGpu = 0
	return nil
end

local function NextFrame(self: Data)
	self.FrameId += 1
	self.LogIndex = 0
	self.LoadedLogIndex = NO_LOG
	LeaveLog(self)
end

local function EnterLog(self: Data): Reached?
	if self.State.Finished then
		return "Done"
	end
	if not self.State.Started and not Start(self) then
		return Finish(self, true)
	end

	if self.FrameId > self.LastFrame then
		local Last = self.Frame
		if not self.Config.SkipFrameBoundaries and Last and self.LoadedFrameId > 0 and not self.IsPreFinished then
			return MarkLastBoundary(self, Last)
		end
		return Finish(self, false)
	end

	if self.FrameId ~= self.LoadedFrameId then
		local Loaded = LoadFrame(self)
		if Loaded then
			return Loaded
		end
	end

	local Frame = self.Frame :: Frame
	if not self.IsPostprocessed and not PrepareFrame(self, Frame) then
		self.FrameId += 1
		return nil
	end
	if self.LogIndex >= Frame.LogCount then
		NextFrame(self)
		return nil
	end
	if self.LogIndex ~= self.LoadedLogIndex then
		local Loaded = LoadLog(self, Frame)
		if Loaded or self.LogIndex ~= self.LoadedLogIndex then
			return Loaded
		end
	end
	self.IsInLog = true
	return nil
end

@native
local function MoveToEntry(self: Data): Reached
	while true do
		if not self.IsInLog then
			local Reached = EnterLog(self)
			if Reached then
				return Reached
			end
			if not self.IsInLog then
				continue
			end
		end

		if self.EntryIndex < self.LogEntryCount then
			return "Entry"
		end
		if self.Config.EmitThreadFrameEnd and not self.IsThreadFrameEndSent then
			return MarkThreadFrameEnd(self, self.Frame :: Frame)
		end
		self.IsInLog = false
		self.LogIndex += 1
		LeaveLog(self)
	end
end

@native
function LogWalk.Step(self: Data): boolean
	while true do
		local Reached = MoveToEntry(self)
		if Reached ~= "Entry" then
			return Reached == "Notice"
		end
		if LogEntry.Read(self) then
			return true
		end
	end
end

return LogWalk
