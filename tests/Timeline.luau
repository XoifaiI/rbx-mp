--[=[
	Timeline tests: hand-built thread logs for what a real capture rarely holds, each answer worked out by hand.
	Ticks that wrap past 48 bits; scopes open before the walk, after it, and across a gap or a skipped paused
	frame, with the depths those make; the GPU thread's edges; labels, literal ones, and ones whose scope is
	only found at its leave; events of every size, with comments, cut short, malformed or orphaned; labels and
	events left out unless asked; timer and thread filters; record buffers that must grow; removed logs and a
	log outside its block

	Run from the project root: zune run tests/Timeline.luau
--]=]

local Container = require("../src/Container")
local Timeline = require("../src/Timeline")

type Container = Container.Container
type Found = Timeline.Timeline
type Entry = { number }

local ScopeLayout = Timeline.ScopeLayout :: { [string]: number }
local LabelLayout = Timeline.LabelLayout :: { [string]: number }
local EventLayout = Timeline.EventLayout :: { [string]: number }

local BLOCK = 7
local THREAD = 2
local GPU = 1
local LEAVE = 0
local ENTER = 1
local LABEL = 3
local LITERAL = 5
local EVENT = 6
local FRAME_LENGTH = 1000
local GPU_LATER = 5

local WIDE_FIELDS = { Start = true, Duration = true, Offset = true, Data = true, Comment = true }
local BYTE_FIELDS = {
	IsOpenAtStart = true,
	IsOpenAtEnd = true,
	IsLiteral = true,
	Type = true,
	ExtraLength = true,
	HasComment = true,
	CommentIsGlobal = true,
	CommentIsLiteral = true,
}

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

local function Label(Kind: number, Offset: number): Entry
	return { Offset % 2 ^ 32, bit32.bor(bit32.lshift(Kind, 29), 0x10000, Offset // 2 ^ 32) }
end

local function Event(Size: number, HasComment: boolean, Type: number?, Data: number?): Entry
	local Value = Data or 0
	local High = bit32.bor(
		bit32.lshift(EVENT, 29),
		bit32.lshift(Size, 26),
		if HasComment then 0x10000000 else 0,
		bit32.lshift(Type or 0, 18),
		Value // 2 ^ 32
	)
	return { Value % 2 ^ 32, High }
end

local function Dependent(Low: number, Fifth: number): Entry
	return { Low, bit32.bor(0xDC000000, Fifth) }
end

local function Comment(Token: number, IsGlobal: boolean, IsLiteral: boolean): Entry
	local Flags = bit32.bor(if IsGlobal then 0x02000000 else 0, if IsLiteral then 0x01000000 else 0)
	return { Token % 2 ^ 32, bit32.bor(0xDC000000, Flags, Token // 2 ^ 32) }
end

type LogSpec = { First: number, Count: number, IsRemoved: boolean, Thread: number }
type FrameSpec = { Id: number, AbsoluteId: number, Logs: { LogSpec }, IsPaused: boolean? }

local function Log(First: number, Count: number, Thread: number?): LogSpec
	return { First = First, Count = Count, IsRemoved = false, Thread = Thread or THREAD }
end

local function Frame(Id: number, AbsoluteId: number, Logs: { LogSpec }): FrameSpec
	return { Id = Id, AbsoluteId = AbsoluteId, Logs = Logs }
end

local function Build(Entries: { Entry }, Specs: { FrameSpec }): (Container, { Timeline.FrameLogs })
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

	local Frames: { Timeline.FrameLogs } = {}
	local At = EntryBytes
	for _, Spec in Specs do
		table.insert(Frames, {
			Id = Spec.Id,
			AbsoluteId = Spec.AbsoluteId,
			LogsAt = At,
			LogCount = #Spec.Logs,
			IsPaused = Spec.IsPaused == true,
			LogTickStartCpu = Spec.Id * FRAME_LENGTH,
			LogTickEndCpu = (Spec.Id + 1) * FRAME_LENGTH,
			LogTickStartGpu = Spec.Id * FRAME_LENGTH + GPU_LATER,
			LogTickEndGpu = (Spec.Id + 1) * FRAME_LENGTH + GPU_LATER,
		})
		for _, Log in Spec.Logs do
			buffer.writeu32(Data, At, Log.Thread)
			buffer.writeu32(Data, At + 4, Log.Count)
			buffer.writeu32(Data, At + 8, Log.First)
			buffer.writeu32(Data, At + 12, BLOCK)
			buffer.writeu8(Data, At + 16, if Log.IsRemoved then 1 else 0)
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

local DEFAULT: Timeline.Options = { GpuThread = GPU, SkipPausedFrames = false, WithLabels = true, WithEvents = true }
local SCOPES_ONLY: Timeline.Options =
	{ GpuThread = GPU, SkipPausedFrames = false, WithLabels = false, WithEvents = false }

local function Walk(Entries: { Entry }, Specs: { FrameSpec }, Options: Timeline.Options?): Found
	local Blocks, Frames = Build(Entries, Specs)
	local Found, Problem = Timeline.Walk(Blocks, Frames, Options or DEFAULT)
	assert(Found, Problem)
	return Found
end

local function WalkOne(Entries: { Entry }, Thread: number?, Options: Timeline.Options?): Found
	return Walk(Entries, { Frame(1, 1, { Log(0, #Entries, Thread) }) }, Options)
end

local function Read(Records: buffer, Layout: { [string]: number }, Index: number, Name: string): number
	local At = (Index - 1) * Layout.Size + Layout[Name]
	if WIDE_FIELDS[Name] then
		return buffer.readf64(Records, At)
	elseif BYTE_FIELDS[Name] then
		return buffer.readu8(Records, At)
	elseif Name == "Depth" then
		return buffer.readi16(Records, At)
	end
	return buffer.readu32(Records, At)
end

local function ScopeField(Found: Found, Index: number, Name: string): number
	return Read(Found.Scopes, ScopeLayout, Index, Name)
end

local function LabelField(Found: Found, Index: number, Name: string): number
	return Read(Found.Labels, LabelLayout, Index, Name)
end

local function EventField(Found: Found, Index: number, Name: string): number
	return Read(Found.Events, EventLayout, Index, Name)
end

local function Timers(Found: Found): string
	local Listed = {}
	for Index = 1, Found.ScopeCount do
		table.insert(Listed, `{ScopeField(Found, Index, "Timer")}@{ScopeField(Found, Index, "Depth")}`)
	end
	return table.concat(Listed, " ")
end

local function CheckWrap()
	local Found = WalkOne({ Scope(ENTER, 5, 2 ^ 48 - 10), Scope(LEAVE, 5, 5) })
	Check("wrap gives one scope", Found.ScopeCount == 1)
	Check("wrap duration", ScopeField(Found, 1, "Duration") == 15, `{ScopeField(Found, 1, "Duration")}`)
	Check("wrap start", ScopeField(Found, 1, "Start") == 2 ^ 48 - 10)

	local Backwards = WalkOne({ Scope(ENTER, 5, 100), Scope(LEAVE, 5, 90) })
	Check("leave before enter is negative", ScopeField(Backwards, 1, "Duration") == -10)

	local BackwardsWrap = WalkOne({ Scope(ENTER, 5, 5), Scope(LEAVE, 5, 2 ^ 48 - 10) })
	Check("leave before enter across the wrap", ScopeField(BackwardsWrap, 1, "Duration") == -15)
end

local function CheckEnterOrder()
	local Found = WalkOne({
		Scope(ENTER, 1, 1010),
		Scope(ENTER, 2, 1020),
		Scope(LEAVE, 2, 1025),
		Scope(ENTER, 3, 1030),
		Scope(LEAVE, 3, 1035),
		Scope(LEAVE, 1, 1040),
	})
	Check("scopes come in enter order", Timers(Found) == "1@0 2@1 3@1", Timers(Found))
	Check("outer duration", ScopeField(Found, 1, "Duration") == 30)
	Check("thread and frame", ScopeField(Found, 2, "Thread") == THREAD and ScopeField(Found, 2, "Frame") == 1)
	local IsCut = ScopeField(Found, 1, "IsOpenAtStart") == 1 or ScopeField(Found, 1, "IsOpenAtEnd") == 1
	Check("closed scopes are not cut", not IsCut)
end

local function CheckOpenAtStart()
	local Found = WalkOne({
		Scope(ENTER, 3, 1010),
		Scope(LEAVE, 3, 1015),
		Scope(LEAVE, 2, 1020),
		Scope(ENTER, 4, 1030),
		Scope(LEAVE, 4, 1035),
		Scope(LEAVE, 1, 1040),
		Scope(ENTER, 5, 1050),
		Scope(LEAVE, 5, 1055),
	})
	Check("open scopes join at their leave, below the start", Timers(Found) == "3@0 2@-1 4@-1 1@-2 5@-2", Timers(Found))
	Check("cut at the frame's start", ScopeField(Found, 2, "Start") == 1000 and ScopeField(Found, 2, "Duration") == 20)
	Check(
		"marked open at start",
		ScopeField(Found, 2, "IsOpenAtStart") == 1 and ScopeField(Found, 4, "IsOpenAtStart") == 1
	)
	Check("named for the first frame", ScopeField(Found, 4, "Frame") == 1)

	local Entries = { Scope(LEAVE, 2, 1020), Scope(LEAVE, 1, 2030), Scope(ENTER, 5, 2040), Scope(LEAVE, 5, 2045) }
	local Later = Walk(Entries, { Frame(1, 1, { Log(0, 1) }), Frame(2, 2, { Log(1, 3) }) })
	Check("cuts in a later frame go further below", Timers(Later) == "2@-1 1@-2 5@-2", Timers(Later))

	local Gpu = WalkOne({ Scope(LEAVE, 9, 1020) }, GPU)
	Check(
		"the GPU thread is cut at the GPU start",
		ScopeField(Gpu, 1, "Start") == 1005,
		`{ScopeField(Gpu, 1, "Start")}`
	)
end

local function CheckOpenAtEnd()
	local Entries = { Scope(ENTER, 1, 1010), Scope(ENTER, 2, 2020), Scope(LEAVE, 2, 2030) }
	local Found = Walk(Entries, { Frame(1, 1, { Log(0, 1) }), Frame(2, 2, { Log(1, 2) }) })
	local Frames = `{ScopeField(Found, 1, "Frame")} {ScopeField(Found, 2, "Frame")}`
	Check("a scope across frames keeps its frame", Frames == "1 2", Frames)
	Check("still open at the end is cut there", ScopeField(Found, 1, "Duration") == 1990)
	Check("marked open at end", ScopeField(Found, 1, "IsOpenAtEnd") == 1 and ScopeField(Found, 2, "IsOpenAtEnd") == 0)

	local Gpu = WalkOne({ Scope(ENTER, 9, 1010) }, GPU)
	Check("the GPU thread is cut at the GPU end", ScopeField(Gpu, 1, "Duration") == 995)
end

local function CheckGaps()
	local Entries = { Scope(ENTER, 3, 1010), Scope(LEAVE, 3, 3050), Scope(ENTER, 4, 2060), Scope(LEAVE, 4, 2070) }
	local function Frames(SecondAbsoluteId: number, IsPaused: boolean?): { FrameSpec }
		local Middle = Frame(2, SecondAbsoluteId, { Log(2, 2) })
		Middle.IsPaused = IsPaused
		return { Frame(1, 20, { Log(0, 1) }), Middle, Frame(3, SecondAbsoluteId + 1, { Log(1, 1) }) }
	end

	local Consecutive = Walk(Entries, Frames(21))
	Check("consecutive frames keep the stack", Timers(Consecutive) == "3@0 4@1", Timers(Consecutive))
	Check("the leave two frames on", ScopeField(Consecutive, 1, "Duration") == 2040)

	local Gap = Walk(Entries, Frames(22))
	Check("a gap cuts open scopes", Timers(Gap) == "3@0 4@0 3@-1", Timers(Gap))
	Check(
		"cut at the end before the gap",
		ScopeField(Gap, 1, "Duration") == 990 and ScopeField(Gap, 1, "IsOpenAtEnd") == 1
	)
	Check(
		"cut at the start after the gap",
		ScopeField(Gap, 3, "Start") == 2000 and ScopeField(Gap, 3, "IsOpenAtStart") == 1
	)

	local Paused = Walk(Entries, Frames(21, true), {
		GpuThread = GPU,
		SkipPausedFrames = true,
		WithLabels = false,
		WithEvents = false,
	})
	Check("a skipped paused frame is not walked", Timers(Paused) == "3@0 3@-1", Timers(Paused))
	Check("cut before the paused frame", ScopeField(Paused, 1, "Duration") == 990)
	Check("cut after it at the next frame", ScopeField(Paused, 2, "Start") == 3000)

	local Walked = Walk(Entries, Frames(21, true))
	Check("a paused frame is walked unless asked", Timers(Walked) == "3@0 4@1", Timers(Walked))
end

local function CheckLabels()
	local Found = WalkOne({
		Label(LABEL, 40),
		Scope(ENTER, 1, 1010),
		Label(LABEL, 2 ^ 40 + 17),
		Label(LITERAL, 0x22D807A4260),
		Scope(LEAVE, 1, 1020),
		Scope(LEAVE, 2, 1030),
		Label(LABEL, 50),
	})
	Check("every label is kept", Found.LabelCount == 4, `{Found.LabelCount}`)
	Check("offsets keep 48 bits", LabelField(Found, 2, "Offset") == 2 ^ 40 + 17)
	Check("a literal has no offset", LabelField(Found, 3, "Offset") == 0 and LabelField(Found, 3, "IsLiteral") == 1)
	Check("a label names its scope", LabelField(Found, 2, "Scope") == 1 and LabelField(Found, 3, "Scope") == 1)
	Check(
		"a label joins the scope cut at its leave",
		LabelField(Found, 1, "Scope") == 2,
		`{LabelField(Found, 1, "Scope")}`
	)
	Check("a label in no scope names none", LabelField(Found, 4, "Scope") == 0)
	Check(
		"labels know frame and thread",
		LabelField(Found, 4, "Frame") == 1 and LabelField(Found, 4, "Thread") == THREAD
	)

	local Unasked = WalkOne({ Label(LABEL, 40), Scope(ENTER, 1, 1010), Scope(LEAVE, 1, 1020) }, nil, SCOPES_ONLY)
	Check("unasked labels are not kept", Unasked.LabelCount == 0 and Timers(Unasked) == "1@0")
end

local function CheckEvents()
	local Entries = {
		Event(0, false, 33, 0x22D28ACAA91),
		Scope(ENTER, 1, 1010),
		Event(1, false, 20, 0x5000005),
		Dependent(0x000000B5, 0xB5),
		Dependent(0x04030201, 0x05),
		Event(2, true, 3, 2 ^ 49 + 7),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Comment(2 ^ 47 + 3, true, false),
		Dependent(0, 0),
		Event(3, false),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(ENTER, 9, 0),
		Scope(LEAVE, 1, 1040),
		Event(1, true, 20),
		Scope(ENTER, 9, 0),
	}
	local Found = WalkOne(Entries)
	Check("event payloads are not scopes", Timers(Found) == "1@0", Timers(Found))
	local Unasked = WalkOne(Entries, nil, SCOPES_ONLY)
	Check("unasked events are passed over whole", Timers(Unasked) == "1@0" and Unasked.EventCount == 0, Timers(Unasked))
	Check("whole events are kept", Found.EventCount == 3, `{Found.EventCount}`)

	Check("small event", EventField(Found, 1, "Type") == 33 and EventField(Found, 1, "Data") == 0x22D28ACAA91)
	Check("small event has nothing extra", EventField(Found, 1, "ExtraLength") == 0)
	Check("an event outside every scope names none", EventField(Found, 1, "Scope") == 0)

	Check("medium event", EventField(Found, 2, "Type") == 20 and EventField(Found, 2, "Data") == 0x5000005)
	Check("medium event has ten bytes", EventField(Found, 2, "ExtraLength") == 10)
	local Extra = {}
	for Byte = 0, 9 do
		table.insert(Extra, buffer.readu8(Found.Events, EventLayout.Size + EventLayout.Extra + Byte))
	end
	local Bytes = table.concat(Extra, ",")
	Check("extra bytes are each dependent's low five", Bytes == "181,0,0,0,181,1,2,3,4,5", Bytes)
	Check("an event names its scope", EventField(Found, 2, "Scope") == 1)

	Check("large event keeps 50 bits of data", EventField(Found, 3, "Data") == 2 ^ 49 + 7)
	Check("large event has twenty bytes", EventField(Found, 3, "ExtraLength") == 20)
	Check("comment token", EventField(Found, 3, "HasComment") == 1 and EventField(Found, 3, "Comment") == 2 ^ 47 + 3)
	Check(
		"comment flags",
		EventField(Found, 3, "CommentIsGlobal") == 1 and EventField(Found, 3, "CommentIsLiteral") == 0
	)
	Check("no comment reads as none", EventField(Found, 2, "HasComment") == 0 and EventField(Found, 2, "Comment") == 0)

	local Orphan = WalkOne({ Dependent(0, 0), Scope(ENTER, 1, 10), Scope(LEAVE, 1, 20) })
	Check("an orphan dependent is passed over alone", Orphan.EventCount == 0 and Timers(Orphan) == "1@0")
end

local function CheckFilters()
	local Entries = {
		Scope(ENTER, 1, 1010),
		Scope(ENTER, 2, 1020),
		Scope(ENTER, 3, 1030),
		Label(LABEL, 60),
		Scope(LEAVE, 3, 1035),
		Scope(LEAVE, 2, 1040),
		Scope(LEAVE, 1, 1050),
	}
	local Allowed = buffer.create(8192)
	buffer.fill(Allowed, 0, 1)
	buffer.writeu8(Allowed, 2, 0)
	local Found = Walk(Entries, { Frame(1, 1, { Log(0, #Entries) }) }, {
		GpuThread = GPU,
		Timers = Allowed,
		SkipPausedFrames = false,
		WithLabels = true,
		WithEvents = true,
	})
	Check("a dropped timer's scopes vanish and what they held moves up", Timers(Found) == "1@0 3@1", Timers(Found))
	Check("labels name the nearest kept scope", LabelField(Found, 1, "Scope") == 2)

	local Others = Walk(Entries, { Frame(1, 1, { Log(0, #Entries) }) }, {
		GpuThread = GPU,
		Threads = { [5] = true },
		SkipPausedFrames = false,
		WithLabels = true,
		WithEvents = true,
	})
	Check("threads not kept are not walked", Others.ScopeCount == 0 and Others.LabelCount == 0)
end

local function CheckGrowth()
	local Leaves = {}
	for Index = 1, 300 do
		table.insert(Leaves, Scope(LEAVE, 1, 1000 + Index))
	end
	local Cut = WalkOne(Leaves)
	Check("scope records grow", Cut.ScopeCount == 300, `{Cut.ScopeCount}`)
	Check("records survive growing", ScopeField(Cut, 1, "Duration") == 1 and ScopeField(Cut, 300, "Duration") == 300)
	Check("depth after many cuts", ScopeField(Cut, 1, "Depth") == -1 and ScopeField(Cut, 300, "Depth") == -300)

	local Mixed = {}
	for Index = 1, 100 do
		table.insert(Mixed, Label(LABEL, Index))
		table.insert(Mixed, Event(0, false, 1, Index))
		table.insert(Mixed, Scope(LEAVE, 1, 1000 + Index))
	end
	local Found = WalkOne(Mixed)
	Check("label records grow", Found.LabelCount == 100 and LabelField(Found, 100, "Offset") == 100)
	Check("event records grow", Found.EventCount == 100 and EventField(Found, 100, "Data") == 100)
	Check(
		"waiting labels join after growing",
		LabelField(Found, 1, "Scope") == 1 and LabelField(Found, 100, "Scope") == 100
	)
	Check(
		"waiting events join after growing",
		EventField(Found, 1, "Scope") == 1 and EventField(Found, 100, "Scope") == 100
	)
end

local function CheckSkippedLogs()
	local Entries = { Scope(ENTER, 1, 10), Scope(LEAVE, 1, 20) }
	local Removed = Log(0, 2)
	Removed.IsRemoved = true
	local Found = Walk(Entries, { Frame(1, 1, { Removed, Log(0, 0) }) })
	Check("removed and empty logs are skipped", Found.ScopeCount == 0)

	local Blocks, Frames = Build(Entries, { Frame(1, 1, { Log(1, 2) }) })
	local Outside, Problem = Timeline.Walk(Blocks, Frames, DEFAULT)
	Check("log past its block is a problem", Outside == nil and type(Problem) == "string", Problem)
end

CheckWrap()
CheckEnterOrder()
CheckOpenAtStart()
CheckOpenAtEnd()
CheckGaps()
CheckLabels()
CheckEvents()
CheckFilters()
CheckGrowth()
CheckSkippedLogs()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
