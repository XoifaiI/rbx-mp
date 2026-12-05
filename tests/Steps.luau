--[=[
	Step tests: hand-built logs and counter trees for what a real capture rarely holds, each answer worked out
	by hand from LibMP's rules. A stack past its 49 kept levels; a scope with more than 16 labels; events with
	data and a comment, and a dependent entry on its own; ticks that wrap past 48 bits within a frame, either way; a gap
	in absolute frame ids and a skipped paused frame, which empty the stacks; a run that fails on a missing
	frame, which empties them too, and an end frame past the session, which does not fail. A counter tree
	deeper than the 20 levels kept, and one whose children loop back. A sample found by frame where the guess
	lands past it

	Run from the project root: zune run tests/Steps.luau
	Interpreted as well: zune run --no-jit tests/Steps.luau
--]=]

local Container = require("../src/Container")
local CounterIterator = require("../src/CounterIterator")
local Descriptors = require("../src/Descriptors")
local KVStore = require("../src/KVStore")
local LogIterator = require("../src/LogIterator")

type Container = Container.Container
type Frame = Descriptors.Frame
type Entry = { number }

local BLOCK = 7
local THREAD = 2
local GPU = 1
local LEAVE = 0
local ENTER = 1
local LABEL = 3
local EVENT = 6
local FRAME_LENGTH = 1000
local TICK_RANGE = 2 ^ 48

local Failures = 0
local Passes = 0

local function Check(Name: string, Condition: boolean, Detail: string?)
	if Condition then
		Passes += 1
		return
	end
	Failures += 1
	print(`FAIL {Name}{if Detail then ": " .. Detail else ""}`)
end

local function Scope(Kind: number, Timer: number, Tick: number): Entry
	local High = bit32.bor(bit32.lshift(Kind, 29), bit32.lshift(Timer, 16), Tick // 2 ^ 32)
	return { Tick % 2 ^ 32, High }
end

local function Label(Offset: number): Entry
	return { Offset, bit32.lshift(LABEL, 29) }
end

local function Event(Size: number, HasComment: boolean, Type: number): Entry
	local High = bit32.bor(
		bit32.lshift(EVENT, 29),
		bit32.lshift(Size, 26),
		if HasComment then 0x10000000 else 0,
		bit32.lshift(Type, 18)
	)
	return { 0, High }
end

local function Dependent(Low: number): Entry
	return { Low, 0xDC000000 }
end

type FrameSpec = { Id: number, AbsoluteId: number, Logs: { { number } }, IsPaused: boolean? }

local function Build(Entries: { Entry }, Specs: { FrameSpec }): (Container, { [number]: Frame })
	local LogCount = 0
	for _, Spec in Specs do
		LogCount += #Spec.Logs
	end
	local EntryBytes = #Entries * 8
	local Data = buffer.create(EntryBytes + LogCount * 24)
	for Index, Entry in Entries do
		buffer.writeu32(Data, (Index - 1) * 8, Entry[1])
		buffer.writeu32(Data, (Index - 1) * 8 + 4, Entry[2])
	end

	local Frames: { [number]: Frame } = {}
	local At = EntryBytes
	for _, Spec in Specs do
		local Start = Spec.Id * FRAME_LENGTH
		Frames[Spec.Id] = {
			Id = Spec.Id,
			AbsoluteId = Spec.AbsoluteId,
			TickStartCpu = Start,
			TickEndCpu = Start + FRAME_LENGTH,
			TickStartGpu = Start,
			TickEndGpu = Start + FRAME_LENGTH,
			LogTickStartCpu = Start,
			LogTickEndCpu = Start + FRAME_LENGTH,
			LogTickStartGpu = Start,
			LogTickEndGpu = Start + FRAME_LENGTH,
			LabelOffsetMin = 0,
			LabelOffsetMax = 0,
			IsPaused = Spec.IsPaused == true,
			IsIncomplete = false,
			LogsAt = At,
			LogCount = #Spec.Logs,
		}
		for _, Log in Spec.Logs do
			buffer.writeu32(Data, At, THREAD)
			buffer.writeu32(Data, At + 4, Log[2])
			buffer.writeu32(Data, At + 8, Log[1])
			buffer.writeu32(Data, At + 12, BLOCK)
			At += 24
		end
	end

	local Blocks: Container = {
		Data = Data,
		Order = { BLOCK },
		PayloadStart = { [BLOCK] = 0 },
		VirtualStart = { [BLOCK] = 0 },
		Size = { [BLOCK] = EntryBytes },
		StoredSize = {},
		Encoding = {},
		BlockType = { [BLOCK] = 1050 },
		TypeMeta = { [BLOCK] = 0 },
		Metadata0Low = { [BLOCK] = 0 },
		Metadata0High = { [BLOCK] = 0 },
		Metadata1Low = { [BLOCK] = 0 },
		Metadata1High = { [BLOCK] = 0 },
	}
	return Blocks, Frames
end

local function Steps(
	Entries: { Entry },
	Specs: { FrameSpec },
	Config: LogIterator.Config?,
	Last: number?
): (LogIterator.LogIterator, { [number]: Frame })
	local Blocks, Frames = Build(Entries, Specs)
	local Source: LogIterator.Source = {
		Blocks = Blocks,
		GpuThread = function(): number
			return GPU
		end,
		FrameRange = function(): (number, number)
			return Specs[1].Id, Last or Specs[#Specs].Id
		end,
		Frame = function(Id: number): Frame?
			return Frames[Id]
		end,
		Label = function(Offset: number): string?
			return `L{Offset}`
		end,
		ThreadIds = function(): { number }
			return { GPU, THREAD }
		end,
		TimerIdsInGroup = function(): { number }
			return {}
		end,
	}
	return LogIterator.New(Source, Config or {}), Frames
end

local function OneFrame(Entries: { Entry }, Config: LogIterator.Config?): LogIterator.LogIterator
	return (Steps(Entries, { { Id = 1, AbsoluteId = 1, Logs = { { 0, #Entries } } } }, Config))
end

local function StepTimes(Iterator: LogIterator.LogIterator, Count: number)
	for _ = 1, Count do
		Iterator:Step()
	end
end

local function CheckOverflow()
	local Entries = {}
	for Level = 1, 50 do
		table.insert(Entries, Scope(ENTER, 1, 1000 + Level))
	end
	local Iterator = OneFrame(Entries, { TrackScopeLabels = true })
	StepTimes(Iterator, 50)
	local State = Iterator.State
	Check("49 levels are kept", State.ThreadStackDepth == 49 and not State.ThreadStackIsOverflowed)
	local Element = Iterator:StackElement(THREAD, 48)
	Check("the 49th level is recorded", Element ~= nil and Element.EnterTimestamp == 1049)
	Iterator:Step()
	Check("the 50th level overflows", State.ThreadStackDepth == 50 and State.ThreadStackIsOverflowed)
	Check("it was not overflowed before", not State.ThreadStackWasOverflowed)
	Check("an overflowed scope has no labels", Iterator:CurrentScopeLabelCount() == 0)
end

local function CheckScopeLabels()
	local Entries = { Scope(ENTER, 1, 1001) }
	for Index = 1, 17 do
		table.insert(Entries, Label(100 + Index))
	end
	table.insert(Entries, Scope(LEAVE, 1, 1500))
	local Iterator = OneFrame(Entries, { TrackScopeLabels = true })
	StepTimes(Iterator, 19)
	Check("the step is the 17th label", Iterator.State.IsLabel and Iterator:Label() == "L117")
	Check("a scope keeps 16 labels", Iterator:CurrentScopeLabelCount() == 16)
	Check("the 16th label is kept", Iterator:CurrentScopeLabel(16) == "L116")
	Check("there is no 17th", Iterator:CurrentScopeLabel(17) == nil)
	Iterator:Step()
	Check("a leave still sees the labels", Iterator.State.IsExit and Iterator:CurrentScopeLabelCount() == 16)
	Check("by level as well", Iterator:ScopeLabelCount(THREAD, 0) == 0 and Iterator:ScopeLabel(THREAD, 0, 1) == nil)
end

local function CheckEvents()
	local Entries = {
		Event(1, true, 7),
		Dependent(11),
		Dependent(12),
		Dependent(13),
		Scope(ENTER, 3, 1100),
		Dependent(14),
		Scope(LEAVE, 3, 1200),
	}
	local Iterator = OneFrame(Entries)
	StepTimes(Iterator, 2)
	local State = Iterator.State
	Check("an event", State.IsEvent and State.EventType == 7 and not State.IsUnknown)
	Check("spans its data and its comment", Iterator:EntryCount() == 4)
	local Low = Iterator:Entry(4)
	Check("whose last word is the comment", Low == 13)
	Iterator:Step()
	Check("the next step is the enter after it", State.IsEnter and State.TimerId == 3 and not State.IsEvent)
	Iterator:Step()
	Check("a dependent on its own is unknown", State.IsEvent and State.IsUnknown and Iterator:EntryCount() == 1)
	Iterator:Step()
	Check("and is followed by the leave", State.IsExit and State.TimerId == 3 and State.Timestamp == 1200)
end

local function CheckWrap()
	local Entries = { Scope(ENTER, 1, TICK_RANGE - 50), Scope(LEAVE, 1, 30) }
	for _, Raw in { false, true } do
		local Iterator, Frames = Steps(
			Entries,
			{ { Id = 1, AbsoluteId = 1, Logs = { { 0, 2 } } } },
			{ SkipTimestampNormalization = Raw }
		)
		local Frame = Frames[1]
		Frame.TickStartCpu = 2 * TICK_RANGE - 100
		Frame.LogTickStartCpu = TICK_RANGE - 100
		Frame.TickEndCpu = 2 * TICK_RANGE + 50
		Frame.LogTickEndCpu = 50
		StepTimes(Iterator, 2)
		local Enter = Iterator.State.Timestamp
		Iterator:Step()
		local Leave = Iterator.State.Timestamp
		if Raw then
			Check("raw ticks are left alone", Enter == TICK_RANGE - 50 and Leave == 30, `{Enter} {Leave}`)
		else
			Check("a tick before the wrap", Enter == 2 * TICK_RANGE - 50, `{Enter}`)
			Check("a tick after the wrap", Leave == 2 * TICK_RANGE + 30, `{Leave}`)
		end
	end
end

local function CheckWrapBack()
	local Iterator, Frames = Steps(
		{ Scope(ENTER, 1, TICK_RANGE - 20) },
		{ { Id = 1, AbsoluteId = 1, Logs = { { 0, 1 } } } }
	)
	local Frame = Frames[1]
	Frame.TickStartCpu = 2 * TICK_RANGE + 10
	Frame.LogTickStartCpu = 10
	Frame.TickEndCpu = 3 * TICK_RANGE + 5
	Frame.LogTickEndCpu = 5
	StepTimes(Iterator, 2)
	local Enter = Iterator.State.Timestamp
	Check("a tick from before a start past the wrap", Enter == 2 * TICK_RANGE - 20, `{Enter}`)
end

local function CheckStitches()
	local Entries = { Scope(ENTER, 1, 1100), Scope(LEAVE, 1, 2100), Scope(LEAVE, 1, 3100) }
	local Gap = Steps(Entries, {
		{ Id = 1, AbsoluteId = 1, Logs = { { 0, 1 } } },
		{ Id = 2, AbsoluteId = 3, Logs = { { 1, 1 } } },
	})
	StepTimes(Gap, 3)
	Check("a gap in absolute ids stitches", Gap.State.IsFrameBoundary and Gap.State.IsFrameStitching)
	Gap:Step()
	Check("and empties the stacks", Gap.State.IsExit and Gap.State.ThreadStackIsUnderflowed)

	local Paused = Steps(Entries, {
		{ Id = 1, AbsoluteId = 1, Logs = { { 0, 1 } } },
		{ Id = 2, AbsoluteId = 2, Logs = { { 1, 1 } }, IsPaused = true },
		{ Id = 3, AbsoluteId = 3, Logs = { { 2, 1 } } },
	}, { SkipPausedFrames = true })
	StepTimes(Paused, 3)
	Check("a skipped paused frame stitches", Paused.State.FrameId == 2 and Paused.State.IsFrameStitching)
	Paused:Step()
	Check("and its logs are passed over", Paused.State.IsFrameBoundary and Paused.State.FrameId == 3)
	Check("the frame after does not stitch", not Paused.State.IsFrameStitching)
	Paused:Step()
	Check("the stacks were emptied", Paused.State.IsExit and Paused.State.ThreadStackIsUnderflowed)
end

local function CheckRunEnds()
	local Entries = { Scope(ENTER, 1, 1100) }
	local Specs: { FrameSpec } = { { Id = 1, AbsoluteId = 1, Logs = { { 0, 1 } } } }
	local Failing = Steps(Entries, Specs, nil, 2)
	local Count = 0
	while Failing:Step() do
		Count += 1
	end
	Check("a missing frame ends the run", Count == 2 and Failing.State.Finished)
	local Stack = Failing:ThreadStack(THREAD)
	Check("and empties the stacks", Stack ~= nil and Stack.Depth == 0)

	local Past = Steps(Entries, Specs, { EndFrameId = 9 })
	Count = 0
	while Past:Step() do
		Count += 1
	end
	Check("an end past the session ends at its last frame", Count == 3 and Past.State.FrameId == 2, `{Count}`)
	local Kept = Past:ThreadStack(THREAD)
	Check("and keeps the stacks", Kept ~= nil and Kept.Depth == 1)
end

local function Counters(Nodes: { [number]: { number } }): CounterIterator.Source
	local Ids = {}
	for Id in Nodes do
		table.insert(Ids, Id)
	end
	table.sort(Ids)
	return {
		CounterIds = function(): { number }
			return Ids
		end,
		Counter = function(Id: number): Descriptors.Counter?
			local Node = Nodes[Id]
			if not Node then
				return nil
			end
			return { Id = Id, Name = `C{Id}`, Parent = Node[1], FirstChild = Node[2], Sibling = 0, Level = 0 }
		end,
	}
end

local function CheckDeepCounters()
	local Nodes = {}
	for Id = 1, 22 do
		Nodes[Id] = { Id - 1, if Id < 22 then Id + 1 else 0 }
	end
	local Walk = CounterIterator.New(Counters(Nodes))
	local Overflowed = {}
	while Walk:Step() do
		if Walk.State.CounterStackIsOverflowed then
			table.insert(Overflowed, Walk.State.CounterId)
		end
	end
	Check("only levels past 20 overflow", table.concat(Overflowed, ",") == "21,22", table.concat(Overflowed, ","))
	Check("the 20th level is kept", Walk:StackElement(19) == 20 and Walk:StackElement(0) == 1)
	Check("the 21st is not", Walk:StackElement(20) == nil)
end

local function CheckLoopingCounters()
	local Walk = CounterIterator.New(Counters({ [1] = { 0, 2 }, [2] = { 1, 1 } }))
	local Visited = {}
	while Walk:Step() do
		table.insert(Visited, Walk.State.CounterId)
	end
	Check("a loop stops at the counter count", table.concat(Visited, ",") == "1,2", table.concat(Visited, ","))
end

local function CheckSampleAtFrame()
	local Samples = { FrameIds = { 1, 2, 3, 10, 11, 12 }, Values = { 10, 20, 30, 100, 110, 120 } }
	Check("a guess past the frame scans back", KVStore.SampleAtFrame(Samples, 10) == 100)
	Check("a guess before the frame scans on", KVStore.SampleAtFrame(Samples, 3) == 30)
	Check("a frame between samples has none", KVStore.SampleAtFrame(Samples, 4) == nil)
	Check(
		"frames outside have none",
		KVStore.SampleAtFrame(Samples, 0) == nil and KVStore.SampleAtFrame(Samples, 13) == nil
	)
	local Same = { FrameIds = { 5, 5 }, Values = { 1, 2 } }
	Check("samples all of one frame give the first", KVStore.SampleAtFrame(Same, 5) == 1)
	Check("no samples give none", KVStore.SampleAtFrame({ FrameIds = {}, Values = {} }, 1) == nil)
end

CheckOverflow()
CheckScopeLabels()
CheckEvents()
CheckWrap()
CheckWrapBack()
CheckStitches()
CheckRunEnds()
CheckDeepCounters()
CheckLoopingCounters()
CheckSampleAtFrame()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
