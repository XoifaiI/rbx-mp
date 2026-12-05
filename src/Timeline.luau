--!strict
--!optimize 2

--[=[
	Timeline: walks the thread logs of a run of frames into records of scopes, and of labels and events when
	asked, each kind in its own buffer of fixed-size records laid out by ScopeLayout, LabelLayout and
	EventLayout; the buffers grow, so each is usually longer than its count. A scope's record is taken at its
	enter, so scopes come in enter order; labels and events name the scope open around them by record number,
	counted from 1, or 0. Each thread keeps its own stack across consecutive frames

	A scope open before the walk is cut at the start of the walk's first frame, and one still open at the end
	is cut at the end of its last; a gap in the frames, or a skipped paused frame, cuts there too. Depth is
	signed and counts from the stack the walk began with, so a scope cut at the start, and any scope entered
	beneath it, is below 0, as LibMP's absolute depth is. Ticks are the log's low 48 bits

	Return type: the Timeline module table
	Example usage:
		local Found, Problem = Timeline.Walk(Blocks, Frames, Options)
		local Depth = buffer.readi16(Found.Scopes, Index * Timeline.ScopeLayout.Size + Timeline.ScopeLayout.Depth)
--]=]

local Container = require("./Container")

type Container = Container.Container

export type ThreadLog = {
	ThreadId: number,
	EntryCount: number,
	Locator: number,
	IsRemoved: boolean,
}

export type FrameLogs = {
	Id: number,
	AbsoluteId: number,
	LogsAt: number,
	LogCount: number,
	IsPaused: boolean,
	LogTickStartCpu: number,
	LogTickEndCpu: number,
	LogTickStartGpu: number,
	LogTickEndGpu: number,
}

export type Options = {
	GpuThread: number,
	Threads: { [number]: boolean }?,
	Timers: buffer?,
	SkipPausedFrames: boolean,
	WithLabels: boolean,
	WithEvents: boolean,
}

export type Timeline = {
	ScopeCount: number,
	Scopes: buffer,
	LabelCount: number,
	Labels: buffer,
	EventCount: number,
	Events: buffer,
}

type Thread = {
	Stack: { number },
	Height: number,
	Base: number,
	WaitingLabels: { number },
	WaitingEvents: { number },
}

type Segment = {
	First: FrameLogs,
	Last: FrameLogs,
	GpuThread: number,
}

local LOG_SIZE = 24
local LOG_THREAD = 0
local LOG_ENTRIES = 4
local LOG_LOW = 8
local LOG_HIGH = 12
local LOG_REMOVED = 16
local ENTRY_SIZE = 8

local SCOPE_SIZE = 32
local SCOPE_START = 0
local SCOPE_DURATION = 8
local SCOPE_FRAME = 16
local SCOPE_THREAD = 20
local SCOPE_TIMER = 24
local SCOPE_DEPTH = 28
local SCOPE_OPEN_AT_START = 30
local SCOPE_OPEN_AT_END = 31

local LABEL_SIZE = 24
local LABEL_OFFSET = 0
local LABEL_SCOPE = 8
local LABEL_FRAME = 12
local LABEL_THREAD = 16
local LABEL_IS_LITERAL = 20

local EVENT_SIZE = 56
local EVENT_DATA = 0
local EVENT_COMMENT = 8
local EVENT_SCOPE = 16
local EVENT_FRAME = 20
local EVENT_THREAD = 24
local EVENT_TYPE = 28
local EVENT_EXTRA_LENGTH = 29
local EVENT_HAS_COMMENT = 30
local EVENT_COMMENT_IS_GLOBAL = 31
local EVENT_COMMENT_IS_LITERAL = 32
local EVENT_EXTRA = 33
local DEPENDENT_BYTES = 5

local LEAVE = 0
local ENTER = 1
local LABEL = 3
local LABEL_LITERAL = 5
local EVENT = 6
local DEPENDENT_SIZE = 3

local TICK_RANGE = 2 ^ 48
local TICK_HALF = 2 ^ 47
local HIGH_WORD = 2 ^ 32
local LEAST_ROOM = 64
local ENTRIES_PER_SCOPE = 2
local ENTRIES_PER_LABEL = 8
local ENTRIES_PER_EVENT = 24

local Timeline = {}

Timeline.ScopeLayout = table.freeze({
	Size = SCOPE_SIZE,
	Start = SCOPE_START,
	Duration = SCOPE_DURATION,
	Frame = SCOPE_FRAME,
	Thread = SCOPE_THREAD,
	Timer = SCOPE_TIMER,
	Depth = SCOPE_DEPTH,
	IsOpenAtStart = SCOPE_OPEN_AT_START,
	IsOpenAtEnd = SCOPE_OPEN_AT_END,
})

Timeline.LabelLayout = table.freeze({
	Size = LABEL_SIZE,
	Offset = LABEL_OFFSET,
	Scope = LABEL_SCOPE,
	Frame = LABEL_FRAME,
	Thread = LABEL_THREAD,
	IsLiteral = LABEL_IS_LITERAL,
})

Timeline.EventLayout = table.freeze({
	Size = EVENT_SIZE,
	Data = EVENT_DATA,
	Comment = EVENT_COMMENT,
	Scope = EVENT_SCOPE,
	Frame = EVENT_FRAME,
	Thread = EVENT_THREAD,
	Type = EVENT_TYPE,
	ExtraLength = EVENT_EXTRA_LENGTH,
	HasComment = EVENT_HAS_COMMENT,
	CommentIsGlobal = EVENT_COMMENT_IS_GLOBAL,
	CommentIsLiteral = EVENT_COMMENT_IS_LITERAL,
	Extra = EVENT_EXTRA,
})

function Timeline.ReadLogs(Data: buffer, Frame: FrameLogs): { ThreadLog }
	local Logs = table.create(Frame.LogCount) :: { ThreadLog }
	for Index = 0, Frame.LogCount - 1 do
		local At = Frame.LogsAt + Index * LOG_SIZE
		Logs[Index + 1] = {
			ThreadId = buffer.readu32(Data, At + LOG_THREAD),
			EntryCount = buffer.readu32(Data, At + LOG_ENTRIES),
			Locator = buffer.readu32(Data, At + LOG_LOW) + buffer.readu32(Data, At + LOG_HIGH) * HIGH_WORD,
			IsRemoved = buffer.readu8(Data, At + LOG_REMOVED) ~= 0,
		}
	end
	return Logs
end

local function Ticks(From: number, To: number): number
	local Difference = To - From
	if Difference >= TICK_HALF then
		return Difference - TICK_RANGE
	elseif Difference < -TICK_HALF then
		return Difference + TICK_RANGE
	end
	return Difference
end

local function Grown(Records: buffer, Size: number): buffer
	local Larger = buffer.create(Size)
	buffer.copy(Larger, 0, Records)
	return Larger
end

@native
local function EntriesIn(Data: buffer, Frames: { FrameLogs }): number
	local Entries = 0
	for _, Current in Frames do
		for At = Current.LogsAt, Current.LogsAt + (Current.LogCount - 1) * LOG_SIZE, LOG_SIZE do
			if buffer.readu8(Data, At + LOG_REMOVED) == 0 then
				Entries += buffer.readu32(Data, At + LOG_ENTRIES)
			end
		end
	end
	return Entries
end

local function NewThread(): Thread
	return { Stack = {}, Height = 0, Base = 0, WaitingLabels = {}, WaitingEvents = {} }
end

local function Adopt(Found: Timeline, State: Thread, Scope: number)
	for _, Label in State.WaitingLabels do
		buffer.writeu32(Found.Labels, Label * LABEL_SIZE + LABEL_SCOPE, Scope + 1)
	end
	for _, Event in State.WaitingEvents do
		buffer.writeu32(Found.Events, Event * EVENT_SIZE + EVENT_SCOPE, Scope + 1)
	end
	table.clear(State.WaitingLabels)
	table.clear(State.WaitingEvents)
end

local function Close(Scopes: buffer, Threads: { [number]: Thread }, Closing: Segment)
	local Last = Closing.Last
	for ThreadId, State in Threads do
		local End = if ThreadId == Closing.GpuThread then Last.LogTickEndGpu else Last.LogTickEndCpu
		for Level = 1, State.Height do
			local Record = State.Stack[Level] * SCOPE_SIZE
			buffer.writef64(Scopes, Record + SCOPE_DURATION, Ticks(buffer.readf64(Scopes, Record + SCOPE_START), End))
			buffer.writeu8(Scopes, Record + SCOPE_OPEN_AT_END, 1)
		end
	end
	table.clear(Threads)
end

local function OutsideBlock(FrameId: number, ThreadId: number): string
	return `frame {FrameId} has a log for thread {ThreadId} that lies outside its block`
end

@native
function Timeline.Walk(Blocks: Container, Frames: { FrameLogs }, Options: Options): (Timeline?, string?)
	local Data = Blocks.Data
	local WithLabels, WithEvents = Options.WithLabels, Options.WithEvents
	local AllEntries = EntriesIn(Data, Frames)
	local ScopeRoom = AllEntries // ENTRIES_PER_SCOPE + LEAST_ROOM
	local LabelRoom = if WithLabels then AllEntries // ENTRIES_PER_LABEL + LEAST_ROOM else 0
	local EventRoom = if WithEvents then AllEntries // ENTRIES_PER_EVENT + LEAST_ROOM else 0
	local Found: Timeline = {
		ScopeCount = 0,
		Scopes = buffer.create(ScopeRoom * SCOPE_SIZE),
		LabelCount = 0,
		Labels = buffer.create(LabelRoom * LABEL_SIZE),
		EventCount = 0,
		Events = buffer.create(EventRoom * EVENT_SIZE),
	}
	local Scopes, Labels, Events = Found.Scopes, Found.Labels, Found.Events
	local ScopeCount, LabelCount, EventCount = 0, 0, 0

	local GpuThread = Options.GpuThread
	local Allowed = Options.Timers
	local Wanted = Options.Threads
	local Threads: { [number]: Thread } = {}
	local Running: Segment? = nil
	local LastAbsoluteId = 0

	for _, Current in Frames do
		local IsGap = LastAbsoluteId > 0 and Current.AbsoluteId ~= LastAbsoluteId + 1
		local IsSkipped = Options.SkipPausedFrames and Current.IsPaused
		LastAbsoluteId = Current.AbsoluteId
		if Running and (IsGap or IsSkipped) then
			Close(Scopes, Threads, Running)
			Running = nil
		end
		if IsSkipped then
			continue
		end

		local Open: Segment = Running or { First = Current, Last = Current, GpuThread = GpuThread }
		Open.Last = Current
		Running = Open
		local FrameId = Current.Id

		for Log = Current.LogsAt, Current.LogsAt + (Current.LogCount - 1) * LOG_SIZE, LOG_SIZE do
			local ThreadId = buffer.readu32(Data, Log + LOG_THREAD)
			local Entries = buffer.readu32(Data, Log + LOG_ENTRIES)
			if Entries == 0 or buffer.readu8(Data, Log + LOG_REMOVED) ~= 0 then
				continue
			end
			if Wanted and not Wanted[ThreadId] then
				continue
			end

			local LogStart = Container.Locate(
				Blocks,
				buffer.readu32(Data, Log + LOG_LOW),
				buffer.readu32(Data, Log + LOG_HIGH),
				Entries * ENTRY_SIZE
			)
			if not LogStart then
				return nil, OutsideBlock(FrameId, ThreadId)
			end

			local State = Threads[ThreadId]
			if not State then
				State = NewThread()
				Threads[ThreadId] = State
			end
			local Stack = State.Stack
			local Height = State.Height
			local Base = State.Base

			local Index = 0
			while Index < Entries do
				local At = LogStart + Index * ENTRY_SIZE
				local Word = buffer.readu32(Data, At + 4)
				local Kind = bit32.rshift(Word, 29)
				Index += 1

				if Kind == ENTER then
					local Timer = bit32.extract(Word, 16, 13)
					if Allowed and buffer.readu8(Allowed, Timer) == 0 then
						continue
					end
					if ScopeCount == ScopeRoom then
						ScopeRoom = math.max(ScopeRoom * 2, LEAST_ROOM)
						Scopes = Grown(Scopes, ScopeRoom * SCOPE_SIZE)
						Found.Scopes = Scopes
					end

					local Record = ScopeCount * SCOPE_SIZE
					buffer.writef64(
						Scopes,
						Record + SCOPE_START,
						buffer.readu32(Data, At) + bit32.band(Word, 0xFFFF) * HIGH_WORD
					)
					buffer.writeu32(Scopes, Record + SCOPE_FRAME, FrameId)
					buffer.writeu32(Scopes, Record + SCOPE_THREAD, ThreadId)
					buffer.writeu32(Scopes, Record + SCOPE_TIMER, Timer)
					buffer.writei16(Scopes, Record + SCOPE_DEPTH, Base + Height)
					Height += 1
					Stack[Height] = ScopeCount
					ScopeCount += 1
				elseif Kind == LEAVE then
					if Allowed and buffer.readu8(Allowed, bit32.extract(Word, 16, 13)) == 0 then
						continue
					end

					local Left = buffer.readu32(Data, At) + bit32.band(Word, 0xFFFF) * HIGH_WORD
					if Height > 0 then
						local Record = Stack[Height] * SCOPE_SIZE
						Height -= 1
						buffer.writef64(
							Scopes,
							Record + SCOPE_DURATION,
							Ticks(buffer.readf64(Scopes, Record + SCOPE_START), Left)
						)
						continue
					end

					if ScopeCount == ScopeRoom then
						ScopeRoom = math.max(ScopeRoom * 2, LEAST_ROOM)
						Scopes = Grown(Scopes, ScopeRoom * SCOPE_SIZE)
						Found.Scopes = Scopes
					end
					Base -= 1
					local First = Open.First
					local CutStart = if ThreadId == GpuThread then First.LogTickStartGpu else First.LogTickStartCpu
					local Record = ScopeCount * SCOPE_SIZE
					buffer.writef64(Scopes, Record + SCOPE_START, CutStart)
					buffer.writef64(Scopes, Record + SCOPE_DURATION, Ticks(CutStart, Left))
					buffer.writeu32(Scopes, Record + SCOPE_FRAME, First.Id)
					buffer.writeu32(Scopes, Record + SCOPE_THREAD, ThreadId)
					buffer.writeu32(Scopes, Record + SCOPE_TIMER, bit32.extract(Word, 16, 13))
					buffer.writei16(Scopes, Record + SCOPE_DEPTH, Base)
					buffer.writeu8(Scopes, Record + SCOPE_OPEN_AT_START, 1)
					Adopt(Found, State, ScopeCount)
					ScopeCount += 1
				elseif (Kind == LABEL or Kind == LABEL_LITERAL) and WithLabels then
					if LabelCount == LabelRoom then
						LabelRoom = math.max(LabelRoom * 2, LEAST_ROOM)
						Labels = Grown(Labels, LabelRoom * LABEL_SIZE)
						Found.Labels = Labels
					end

					local Record = LabelCount * LABEL_SIZE
					if Kind == LABEL then
						buffer.writef64(
							Labels,
							Record + LABEL_OFFSET,
							buffer.readu32(Data, At) + bit32.band(Word, 0xFFFF) * HIGH_WORD
						)
					else
						buffer.writeu8(Labels, Record + LABEL_IS_LITERAL, 1)
					end
					buffer.writeu32(Labels, Record + LABEL_FRAME, FrameId)
					buffer.writeu32(Labels, Record + LABEL_THREAD, ThreadId)
					if Height > 0 then
						buffer.writeu32(Labels, Record + LABEL_SCOPE, Stack[Height] + 1)
					else
						table.insert(State.WaitingLabels, LabelCount)
					end
					LabelCount += 1
				elseif Kind == EVENT then
					local Size = bit32.extract(Word, 26, 2)
					local HasComment = bit32.extract(Word, 28, 1)
					if HasComment == 1 and Size == DEPENDENT_SIZE then
						continue
					end
					local Dependents = 2 * Size
					Index += Dependents + HasComment
					if not WithEvents or Size == DEPENDENT_SIZE or Index > Entries then
						continue
					end
					if EventCount == EventRoom then
						EventRoom = math.max(EventRoom * 2, LEAST_ROOM)
						Events = Grown(Events, EventRoom * EVENT_SIZE)
						Found.Events = Events
					end

					local Record = EventCount * EVENT_SIZE
					buffer.writef64(
						Events,
						Record + EVENT_DATA,
						buffer.readu32(Data, At) + bit32.band(Word, 0x3FFFF) * HIGH_WORD
					)
					buffer.writeu32(Events, Record + EVENT_FRAME, FrameId)
					buffer.writeu32(Events, Record + EVENT_THREAD, ThreadId)
					buffer.writeu8(Events, Record + EVENT_TYPE, bit32.extract(Word, 18, 8))
					buffer.writeu8(Events, Record + EVENT_EXTRA_LENGTH, Dependents * DEPENDENT_BYTES)
					for Dependent = 1, Dependents do
						local Into = Record + EVENT_EXTRA + (Dependent - 1) * DEPENDENT_BYTES
						buffer.copy(Events, Into, Data, At + Dependent * ENTRY_SIZE, DEPENDENT_BYTES)
					end
					if HasComment == 1 then
						local Comment = At + (Dependents + 1) * ENTRY_SIZE
						local CommentHigh = buffer.readu32(Data, Comment + 4)
						local Token = buffer.readu32(Data, Comment) + bit32.band(CommentHigh, 0xFFFF) * HIGH_WORD
						buffer.writef64(Events, Record + EVENT_COMMENT, Token)
						buffer.writeu8(Events, Record + EVENT_HAS_COMMENT, 1)
						buffer.writeu8(Events, Record + EVENT_COMMENT_IS_GLOBAL, bit32.extract(CommentHigh, 25, 1))
						buffer.writeu8(Events, Record + EVENT_COMMENT_IS_LITERAL, bit32.extract(CommentHigh, 24, 1))
					end
					if Height > 0 then
						buffer.writeu32(Events, Record + EVENT_SCOPE, Stack[Height] + 1)
					else
						table.insert(State.WaitingEvents, EventCount)
					end
					EventCount += 1
				end
			end
			State.Height = Height
			State.Base = Base
		end
	end

	Found.ScopeCount = ScopeCount
	Found.LabelCount = LabelCount
	Found.EventCount = EventCount
	if Running then
		Close(Scopes, Threads, Running)
	end
	return Found, nil
end

return Timeline
