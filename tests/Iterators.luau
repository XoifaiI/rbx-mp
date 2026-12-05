--[=[
	Iterator tests: the log and counter iterators are stepped through the runs LibMP 1.1 was stepped through
	for the same captures (tests/fixtures/capture.iterators.json, stream.json), and every step is hashed the
	same way: the whole state, the entry words, label texts, the thread's stack, the top scope and its labels.
	A run is legs, each after a Rewind, a RewindTo or a segment selected, so cold and warm starts are both
	held, including a run that carries its stacks from one segment of a stream into the next. The first 256
	steps of each leg are hashed one by one, so a failure names the step. Also wrong configs and arguments,
	which must raise an error that names the calling line

	Run from the project root: zune run tests/Iterators.luau
	Interpreted as well: zune run --no-jit tests/Iterators.luau
--]=]

local MicroProfile = require("../src")

local fs = zune.fs
local json = zune.serde.json

local FIXTURES = "tests/fixtures/"
local WORD = 2 ^ 32
local STACK_LEVELS = 50
local COUNTER_LEVELS = 22

local FIELDS = {
	"Started",
	"Finished",
	"FrameId",
	"FrameAbsoluteId",
	"ThreadId",
	"IsGpuThread",
	"TimerId",
	"Timestamp",
	"TimestampGpu",
	"FrameChanged",
	"ThreadChanged",
	"IsEnter",
	"IsExit",
	"IsLabel",
	"IsEvent",
	"IsUnknown",
	"IsFrameBoundary",
	"IsFrameStitching",
	"IsThreadFrameEnd",
	"ThreadStackDepth",
	"ThreadStackIsUnderflowed",
	"ThreadStackIsOverflowed",
	"ThreadStackWasOverflowed",
	"ThreadPrevTimestamp",
	"EntryLocator",
	"EntryTypeRaw",
	"EventType",
}
local STACK = { "Depth", "DepthAbsolute", "DepthAbsoluteMin", "IsUnderflowed", "IsOverflowed", "WasOverflowed" }
local ELEMENT = { "EnterFrameId", "EnterTimerId", "EnterEntryLocator", "EnterTimestamp", "EnterTimestampFrameLocal" }
local COUNTER_FIELDS = {
	"Started",
	"Finished",
	"CounterId",
	"ParentId",
	"Level",
	"RelativeLevel",
	"RootLevel",
	"IndexInSiblings",
	"IsLeaf",
	"HierarchyChanged",
	"CounterStackIsOverflowed",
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

local function ReadFixture(Name: string): buffer
	return fs.readFile(FIXTURES .. Name, true) :: buffer
end

local function MixWord(Hash: number, Word: number): number
	return (Hash * 31 + Word) % WORD
end

local function Mix(Hash: number, Value: any): number
	if Value == nil then
		return MixWord(Hash, 0xFFFFFFFF)
	elseif type(Value) == "boolean" then
		return MixWord(Hash, if Value then 1 else 2)
	elseif type(Value) == "string" then
		Hash = MixWord(Hash, #Value)
		for Index = 1, #Value do
			Hash = MixWord(Hash, string.byte(Value, Index))
		end
		return Hash
	end
	return MixWord(MixWord(Hash, Value % WORD), Value // WORD)
end

local function LogStepHash(Steps: MicroProfile.LogIterator, Config: any, Result: boolean): number
	local State = Steps.State :: any
	local Hash = Mix(0, Result)
	for _, Field in FIELDS do
		Hash = Mix(Hash, State[Field])
	end
	local Count = Steps:EntryCount()
	Hash = Mix(Hash, Count)
	for Index = 1, Count do
		local Low, High = Steps:Entry(Index)
		Hash = Mix(Mix(Hash, Low), High)
	end
	if State.IsLabel then
		Hash = Mix(Hash, Steps:Label())
	end
	local Thread = State.ThreadId
	local Stack = Steps:ThreadStack(Thread) :: any
	if Stack and not State.IsFrameBoundary then
		for _, Field in STACK do
			Hash = Mix(Hash, Stack[Field])
		end
		local Level = Stack.Depth - 1
		local Element = if Level >= 0 and Level < STACK_LEVELS then Steps:StackElement(Thread, Level) :: any else nil
		if Element then
			for _, Field in ELEMENT do
				Hash = Mix(Hash, Element[Field])
			end
			Hash = Mix(Hash, Steps:ScopeLabelCount(Thread, Level))
		end
	end
	if Config.TrackScopeLabels then
		local Labels = Steps:CurrentScopeLabelCount()
		Hash = Mix(Hash, Labels)
		for Index = 1, Labels do
			Hash = Mix(Hash, Steps:CurrentScopeLabel(Index))
		end
	end
	return Hash
end

local function CheckLeg(Name: string, Steps: MicroProfile.LogIterator, Config: any, Leg: any)
	local Count, Digest = 0, 0
	local FirstDifference: number? = nil
	while true do
		local Result = Steps:Step()
		local Hash = LogStepHash(Steps, Config, Result)
		Count += 1
		Digest = MixWord(Digest, Hash)
		if not FirstDifference and Count <= #Leg.Early and Hash ~= Leg.Early[Count] then
			FirstDifference = Count
		end
		if not Result or Count > Leg.Steps then
			break
		end
	end
	Check(`{Name} first {#Leg.Early} steps`, FirstDifference == nil, `step {FirstDifference} differs`)
	Check(`{Name} steps`, Count == Leg.Steps, `{Count} vs {Leg.Steps}`)
	Check(`{Name} digest`, Digest == Leg.Digest)
end

local function CheckLogRun(Name: string, Profile: MicroProfile.Profile, Run: any)
	if Run.Segment then
		assert(Profile:SelectSegment(Run.Segment))
	end
	local Steps = Profile:LogIterator(Run.Config)
	for Index, Leg in Run.Legs do
		if Leg.Action == "Rewind" then
			Steps:Rewind()
		elseif Leg.Action == "RewindTo" then
			Steps:RewindTo(Leg.First, Leg.Last)
		elseif Leg.Action == "SelectSegment" then
			assert(Profile:SelectSegment(Leg.Segment))
			Steps:RewindTo(Profile.FirstFrame, Profile.LastFrame)
		end
		CheckLeg(`{Name} {Run.Name} leg {Index} ({Leg.Action})`, Steps, Run.Config, Leg)
	end
end

local function CheckCounterRun(Name: string, Profile: MicroProfile.Profile, Run: any)
	local Counters = Profile:CounterIterator(Run.Roots)
	local Count, Digest = 0, 0
	local FirstDifference: number? = nil
	for _ = 1, 2 do
		while true do
			local Result = Counters:Step()
			local State = Counters.State :: any
			local Hash = Mix(0, Result)
			for _, Field in COUNTER_FIELDS do
				Hash = Mix(Hash, State[Field])
			end
			for Level = 0, COUNTER_LEVELS - 1 do
				Hash = Mix(Hash, Counters:StackElement(Level) or 0)
			end
			Count += 1
			Digest = MixWord(Digest, Hash)
			if not FirstDifference and Count <= #Run.Early and Hash ~= Run.Early[Count] then
				FirstDifference = Count
			end
			if not Result or Count > Run.Steps then
				break
			end
		end
	end
	local Label = `{Name} counters from {if Run.Roots then "given roots" else "every root"}`
	Check(`{Label} first steps`, FirstDifference == nil, `step {FirstDifference} differs`)
	Check(`{Label} steps`, Count == Run.Steps, `{Count} vs {Run.Steps}`)
	Check(`{Label} digest`, Digest == Run.Digest)
end

local function CheckCapture(Name: string, File: string, AnswersFile: string)
	local Answers = json.decode(buffer.tostring(ReadFixture(AnswersFile)))
	local Profile = assert(MicroProfile.Open(ReadFixture(File)))
	for _, Run in Answers.Logs do
		CheckLogRun(Name, Profile, Run)
	end
	if #Profile.Tracks > 0 then
		assert(Profile:SelectSegment(1))
	end
	for _, Run in Answers.Counters do
		CheckCounterRun(Name, Profile, Run)
	end
end

local function CheckFinishedRun()
	local Profile = assert(MicroProfile.Open(ReadFixture("capture.gprx")))
	local Steps = Profile:LogIterator({ StartFrameId = Profile.FirstFrame, EndFrameId = Profile.FirstFrame })
	while Steps:Step() do
	end
	Check("a finished run says so", Steps.State.Finished and not Steps.State.Started)
	Check("a finished run stays finished", not Steps:Step())
	Check("a finished run has no entry", Steps:EntryCount() == 0 and Steps:Entry(1) == nil)
	Check("a level past the stack has no element", Steps:StackElement(Profile.GpuThread, STACK_LEVELS) == nil)
	Check("an unknown thread has no stack", Steps:ThreadStack(0xFFFFFF) == nil)

	local Empty = Profile:LogIterator({ StartFrameId = Profile.LastFrame + 5, EndFrameId = Profile.LastFrame + 9 })
	local Count = 0
	while Empty:Step() do
		Count += 1
	end
	Check("a run that starts past the capture steps nothing", Count == 0, `{Count} steps`)
end

local function CheckWrongArguments()
	local Profile = assert(MicroProfile.Open(ReadFixture("capture.gprx")))
	local Calls: { [string]: () -> () } = {
		["LogIterator with a config that is not a table"] = function()
			Profile:LogIterator(5 :: any)
		end,
		["LogIterator with an unknown field"] = function()
			Profile:LogIterator({ SkipEverything = true } :: any)
		end,
		["LogIterator with a switch that is not a boolean"] = function()
			Profile:LogIterator({ SkipEvents = 1 } :: any)
		end,
		["LogIterator with a negative frame"] = function()
			Profile:LogIterator({ StartFrameId = -1 })
		end,
		["LogIterator with a name in a list"] = function()
			Profile:LogIterator({ TimerIds = { "Render" } } :: any)
		end,
		["CounterIterator with roots that are not a list"] = function()
			Profile:CounterIterator(3 :: any)
		end,
		["SelectTrack with a fraction"] = function()
			Profile:SelectTrack(1.5)
		end,
		["SelectSegment with a name"] = function()
			Profile:SelectSegment("first" :: any)
		end,
		["FindTimerId with a number"] = function()
			Profile:FindTimerId(5 :: any)
		end,
		["FindTimerIdsByGroupName with a string for case"] = function()
			Profile:FindTimerIdsByGroupName("*", "yes" :: any)
		end,
		["LastCounterSample with a name"] = function()
			Profile:LastCounterSample("memory" :: any)
		end,
	}
	for Name, Call in Calls do
		local Ran, Message = pcall(Call)
		Check(`{Name} throws`, not Ran)
		Check(`{Name} blames the caller`, string.find(tostring(Message), "tests", 1, true) ~= nil, tostring(Message))
	end
end

CheckCapture("capture", "capture.gprx", "capture.iterators.json")
CheckCapture("stream", "stream.gprx", "stream.json")
CheckFinishedRun()
CheckWrongArguments()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
