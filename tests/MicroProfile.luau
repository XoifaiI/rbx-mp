--[=[
	MicroProfile tests: everything the reader answers outside the timeline is compared with what LibMP 1.1
	answered for the same capture (tests/fixtures/*.json): descriptors, frames, counters and their samples, ids
	found by name mask, and the platform, place and time samples. A label text, once kept, must answer only
	its own offset. The same capture written in every other container form (scripts/encoded_fixtures.py) must
	give the same answers. Also the hash and double test vectors from the spec, the fallback when the end index
	is damaged, bad input, and wrong arguments, which must raise an error that names the calling line. The
	timeline is tested in tests/Walks.luau

	Run from the project root: zune run tests/MicroProfile.luau
	Interpreted as well: zune run --no-jit tests/MicroProfile.luau
--]=]

local MicroProfile = require("../src")
local Container = require("../src/Container")
local KVStore = require("../src/KVStore")

local fs = zune.fs
local json = zune.serde.json

local FIXTURES = "tests/fixtures/"
local GPU_TICK_SLACK = 2 ^ 11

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

local function CheckHashVectors()
	local Vectors = {
		{ 0x7F000001, 0xCB0C5B8C },
		{ 0x7F00001E, 0xE20C7FC1 },
		{ 0x7F00001F, 0xE10C7E2E },
		{ 0x7F00000E, 0xD20C6691 },
		{ 0x7F000010, 0xDC0C764F },
		{ 0x7F000012, 0xDE0C7975 },
		{ 0x20000001, 0x640C5B8C },
		{ 0x0F000001, 0x7B0C5B8C },
	}
	for _, Vector in Vectors do
		local Hash = KVStore.Hash(Vector[1])
		Check(`hash {string.format("%08X", Vector[1])}`, Hash == Vector[2], string.format("got %08X", Hash))
	end
end

local function CheckDoubleVectors()
	local Vectors = {
		{ 0x00000000, 0x10640000, 67108864 },
		{ 0x19999999, 0x0FEE6666, 0.09999999999999987 },
		{ 0x00000000, 0x00000000, 0 },
		{ 0x00000000, 0x2FFC0000, -1 },
	}
	for _, Vector in Vectors do
		local Value = KVStore.Double(Vector[1], Vector[2])
		Check(`double {Vector[3]}`, Value == Vector[3], `got {Value}`)
	end
end

local function CheckCounters(Name: string, Profile: MicroProfile.Profile, Answers: any)
	local CounterIds = Profile:CounterIds()
	Check(`{Name} counter count`, #CounterIds == #Answers.Counters, `{#CounterIds} vs {#Answers.Counters}`)
	for Index, Expected in Answers.Counters do
		local Id = Expected.CounterId
		Check(`{Name} counter order {Index}`, CounterIds[Index] == Id)
		local Counter = Profile:Counter(Id)
		local Matches = Counter ~= nil
			and Counter.Name == Expected.CounterName
			and Counter.Parent == Expected.Parent
			and Counter.Sibling == Expected.Sibling
			and Counter.FirstChild == Expected.FirstChild
			and Counter.Level == Expected.Level
		Check(`{Name} counter {Id}`, Matches)

		local Samples, Problem = Profile:CounterSamples(Id)
		if not Samples then
			Check(`{Name} counter {Id} samples`, false, Problem)
			continue
		end
		local Same = #Samples.FrameIds == #Expected.FrameIds and #Samples.Values == #Expected.Values
		for Sample, FrameId in Expected.FrameIds do
			Same = Same and Samples.FrameIds[Sample] == FrameId and Samples.Values[Sample] == Expected.Values[Sample]
		end
		Check(`{Name} counter {Id} samples`, Same, `{#Samples.FrameIds} vs {#Expected.FrameIds}`)
	end

	Check(`{Name} unknown counter`, Profile:Counter(0xFFFFFF) == nil)
	local None = Profile:CounterSamples(0xFFFFFF)
	Check(`{Name} unknown counter has no samples`, None ~= nil and #None.FrameIds == 0)
end

local function CheckDescriptors(Name: string, Profile: MicroProfile.Profile, Answers: any)
	Check(`{Name} first frame`, Profile.FirstFrame == Answers.FrameIdMin, `{Profile.FirstFrame}`)
	Check(`{Name} last frame`, Profile.LastFrame == Answers.FrameIdMax, `{Profile.LastFrame}`)
	Check(`{Name} cpu tick rate`, Profile.TickToMsCpu == Answers.Global.TickToMsCpu)
	Check(`{Name} gpu tick rate`, Profile.TickToMsGpu == Answers.Global.TickToMsGpu)

	local ThreadIds = Profile:ThreadIds()
	Check(`{Name} thread count`, #ThreadIds == #Answers.Threads, `{#ThreadIds} vs {#Answers.Threads}`)
	for Index, Expected in Answers.Threads do
		Check(`{Name} thread order {Index}`, ThreadIds[Index] == Expected.ThreadId)
		local Thread = Profile:Thread(Expected.ThreadId)
		local Matches = Thread ~= nil
			and Thread.Name == Expected.ThreadName
			and Thread.BufferSize == Expected.BufferSize
			and Thread.IsGpu == Expected.IsGpu
		Check(`{Name} thread {Expected.ThreadId}`, Matches)
		if Expected.IsGpu then
			Check(`{Name} gpu thread`, Profile.GpuThread == Expected.ThreadId, `{Profile.GpuThread}`)
		end
	end

	local TimerIds = Profile:TimerIds()
	Check(`{Name} timer count`, #TimerIds == #Answers.Timers, `{#TimerIds} vs {#Answers.Timers}`)
	for Index, Expected in Answers.Timers do
		Check(`{Name} timer order {Index}`, TimerIds[Index] == Expected.TimerId)
		local Timer = Profile:Timer(Expected.TimerId)
		local Matches = Timer ~= nil
			and Timer.Name == Expected.TimerName
			and Timer.GroupId == Expected.GroupId
			and Timer.Color == Expected.Color
			and Timer.IsUserTimer == Expected.IsUserTimer
		Check(`{Name} timer {Expected.TimerId}`, Matches)
	end

	Check(`{Name} group count`, Profile:GroupCount() == #Answers.Groups, `{Profile:GroupCount()}`)
	for _, Expected in Answers.Groups do
		local Group = Profile:Group(Expected.GroupId)
		local Matches = Group ~= nil
			and Group.Name == Expected.GroupName
			and Group.Color == Expected.Color
			and Group.IsGpu == Expected.IsGpu
		Check(`{Name} group {Expected.GroupId}`, Matches)
	end
end

local function LogTick(Tick: number): number
	return Tick % 2 ^ 48
end

local function CheckFrames(Name: string, Profile: MicroProfile.Profile, Answers: any)
	Check(`{Name} frame count`, #Answers.Frames == Profile.LastFrame - Profile.FirstFrame + 1)
	for _, Expected: any in Answers.Frames do
		local Frame = Profile:Frame(Expected.FrameId)
		if not Frame then
			Check(`{Name} frame {Expected.FrameId}`, false, "missing")
			continue
		end

		local Matches = Frame.Id == Expected.FrameId
			and Frame.AbsoluteId == Expected.FrameAbsoluteId
			and Frame.LogTickStartCpu == LogTick(Expected.TickStartCpu)
			and Frame.LogTickEndCpu == LogTick(Expected.TickEndCpu)
			and Frame.TickStartCpu == Expected.TickStartCpu
			and Frame.TickEndCpu == Expected.TickEndCpu
			and math.abs(Frame.TickStartGpu - Expected.TickStartGpu) <= GPU_TICK_SLACK
			and math.abs(Frame.TickEndGpu - Expected.TickEndGpu) <= GPU_TICK_SLACK
			and math.abs(Frame.LogTickStartGpu - LogTick(Expected.TickStartGpu)) <= GPU_TICK_SLACK
			and math.abs(Frame.LogTickEndGpu - LogTick(Expected.TickEndGpu)) <= GPU_TICK_SLACK
			and Frame.LabelOffsetMin == Expected.LabelOffsetMin
			and Frame.LabelOffsetMax == Expected.LabelOffsetMax
			and Frame.IsPaused == Expected.IsPaused
			and Frame.IsIncomplete == Expected.IsIncomplete
			and Frame.LogCount == #Expected.ThreadLogs
		Check(`{Name} frame {Expected.FrameId}`, Matches)

		local Logs: { MicroProfile.ThreadLog } = Profile:ThreadLogs(Expected.FrameId) or {}
		for Index, Log in Expected.ThreadLogs do
			local Actual = Logs[Index]
			local LogMatches = Actual ~= nil
				and Actual.ThreadId == Log.ThreadId
				and Actual.EntryCount == Log.LogEntriesNum
				and Actual.Locator == Log.LogStartLocator
				and Actual.IsRemoved == Log.IsRemoved
			Check(`{Name} frame {Expected.FrameId} log {Index}`, LogMatches)
		end
	end
end

local function CheckFinds(Name: string, Profile: MicroProfile.Profile, Answers: any)
	local Find = {
		Timers = Profile.FindTimerIds,
		Threads = Profile.FindThreadIds,
		Groups = Profile.FindGroupIds,
		Counters = Profile.FindCounterIds,
	}
	for _, Case in Answers.Finds do
		local Found = Find[Case.Kind](Profile, Case.Mask, Case.CaseSensitive)
		local Same = #Found == #Case.Ids
		for Index, Id in Case.Ids do
			Same = Same and Found[Index] == Id
		end
		local Detail = `{#Found} ids vs {#Case.Ids}`
		Check(`{Name} find {Case.Kind} "{Case.Mask}" case {Case.CaseSensitive}`, Same, Detail)
	end
end

local function SameSamples(Samples: MicroProfile.Samples?, Expected: any): boolean
	if not Samples or #Samples.FrameIds ~= #Expected.FrameIds or #Samples.Values ~= #Expected.Values then
		return false
	end
	for Index, FrameId in Expected.FrameIds do
		if Samples.FrameIds[Index] ~= FrameId or Samples.Values[Index] ~= Expected.Values[Index] then
			return false
		end
	end
	return true
end

local function CheckSystemInfo(Name: string, Profile: MicroProfile.Profile, Answers: any)
	local Platform = Profile:PlatformInfo()
	Check(`{Name} has platform info`, (Platform ~= nil) == Answers.HasPlatformInfo)
	Check(`{Name} platform info`, Platform == nil or Platform == Answers.PlatformInfo, Platform)
	Check(`{Name} place ids`, SameSamples(Profile:PlaceIdSamples(), Answers.PlaceIdSamples))
	Check(`{Name} utc timestamps`, SameSamples(Profile:UtcTimestampSamples(), Answers.UtcTimestampSamples))
	Check(`{Name} offset 0 is no label`, Profile:Label(0) == nil)
	Check(`{Name} an offset outside every region is no label`, Profile:Label(2 ^ 52) == nil)
end

local function CheckKeptLabels(Name: string, Data: buffer, Profile: MicroProfile.Profile)
	local Found = assert(Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, { WithLabels = true }))
	local Layout = MicroProfile.LabelLayout
	local Same = true
	for Index = 0, math.min(Found.LabelCount, 20) - 1 do
		local Offset = buffer.readf64(Found.Labels, Index * Layout.Size + Layout.Offset)
		local Kept = Profile:Label(Offset)
		local Unasked = assert(MicroProfile.Open(Data))
		Same = Same and Profile:Label(Offset + 1) == Unasked:Label(Offset + 1) and Profile:Label(Offset) == Kept
	end
	Check(`{Name} a kept label text answers only its own offset`, Same)
end

local function CheckCapture(Name: string, File: string)
	local Data = ReadFixture(File)
	local Answers = json.decode(buffer.tostring(ReadFixture(`{Name}.json`)))

	local Profile, Problem = MicroProfile.Open(Data)
	if not Profile then
		Check(`{File} opens`, false, Problem)
		return
	end
	CheckDescriptors(File, Profile, Answers)
	CheckFrames(File, Profile, Answers)
	CheckCounters(File, Profile, Answers)
	CheckFinds(File, Profile, Answers)
	CheckSystemInfo(File, Profile, Answers)
	CheckKeptLabels(File, Data, Profile)
end

local function CheckDamagedIndex()
	local Data = ReadFixture("capture.gprx")
	local Indexed = Container.Read(Data)

	local Total = buffer.len(Data)
	local IndexStart = Total - buffer.readu32(Data, Total - 20)
	local Damaged = buffer.create(Total)
	buffer.copy(Damaged, 0, Data)
	buffer.writeu32(Damaged, IndexStart + 32, 8)
	local Walked = Container.Read(Damaged)

	Check("walk finds blocks", Indexed ~= nil and Walked ~= nil)
	if not Indexed or not Walked then
		return
	end
	Check("walk finds every block", #Walked.Order == #Indexed.Order, `{#Walked.Order} vs {#Indexed.Order}`)
	for Index, Id in Indexed.Order do
		local Same = Walked.Order[Index] == Id
			and Walked.PayloadStart[Id] == Indexed.PayloadStart[Id]
			and Walked.Size[Id] == Indexed.Size[Id]
			and Walked.VirtualStart[Id] == Indexed.VirtualStart[Id]
		Check(`walk block {Id}`, Same)
	end

	local Profile = MicroProfile.Open(Damaged)
	Check("walked capture opens", Profile ~= nil)
	if Profile then
		local Found = Profile:Timeline(Profile.FirstFrame, Profile.LastFrame)
		Check("walked capture has scopes", Found ~= nil and Found.ScopeCount > 0)
	end
end

local function CheckBadInput()
	local Data = ReadFixture("capture.gprx")
	local function Slice(Length: number): buffer
		local Part = buffer.create(Length)
		buffer.copy(Part, 0, Data, 0, Length)
		return Part
	end

	local Html = ReadFixture("capture.x.html")
	local function Changed(At: number, Character: string): buffer
		local Copy = buffer.create(buffer.len(Html))
		buffer.copy(Copy, 0, Html)
		buffer.writestring(Copy, At, Character)
		return Copy
	end
	local function HtmlSlice(Length: number): buffer
		local Part = buffer.create(Length)
		buffer.copy(Part, 0, Html, 0, Length)
		return Part
	end

	local Cases = {
		{ "empty", buffer.create(0) },
		{ "one header short", Slice(31) },
		{ "header only", Slice(32) },
		{ "zeros", buffer.create(4096) },
		{ "text header of spaces", buffer.fromstring("<!--A0BF" .. string.rep(" ", 60)) },
		{ "first half", Slice(buffer.len(Data) // 2) },
		{ "all but the last byte", Slice(buffer.len(Data) - 1) },
		{ "text cut in half", HtmlSlice(buffer.len(Html) // 2) },
		{ "text with a header digit that is not hex", Changed(140, "G") },
		{ "text with a character that is not Base64", Changed(1000, "!") },
		{ "text with a wrong Base64 character", Changed(200000, "A") },
	}
	for _, Case in Cases do
		local Ran, Profile, Problem = pcall(MicroProfile.Open, Case[2] :: buffer)
		Check(`bad input {Case[1]} does not throw`, Ran, tostring(Profile))
		Check(`bad input {Case[1]} explains`, Ran and (Profile ~= nil or type(Problem) == "string"))
		if Ran and Profile then
			local WalkRan = pcall(Profile.Timeline, Profile, Profile.FirstFrame, Profile.LastFrame, nil)
			Check(`bad input {Case[1]} timeline does not throw`, WalkRan)
		end
	end
end

local function CheckWrongArguments()
	local Profile = assert(MicroProfile.Open(ReadFixture("capture.gprx")))
	local First, Last = Profile.FirstFrame, Profile.LastFrame
	local Calls: { [string]: () -> () } = {
		["Open with a string"] = function()
			MicroProfile.Open("not a buffer" :: any)
		end,
		["Label with a string"] = function()
			Profile:Label("12" :: any)
		end,
		["FindTimerIds with a number"] = function()
			Profile:FindTimerIds(5 :: any)
		end,
		["FindThreadIds with a string for case"] = function()
			Profile:FindThreadIds("*", "yes" :: any)
		end,
		["FindGroupIds with nothing"] = function()
			Profile:FindGroupIds(nil :: any)
		end,
		["FindCounterIds with a table"] = function()
			Profile:FindCounterIds({} :: any)
		end,
		["Timeline with a string frame"] = function()
			Profile:Timeline("1" :: any, Last)
		end,
		["Timeline with a filter that is not a table"] = function()
			Profile:Timeline(First, Last, true :: any)
		end,
		["Timeline with an unknown filter field"] = function()
			Profile:Timeline(First, Last, { ThreadIds = { 2 } } :: any)
		end,
		["Timeline with a list that is not a list"] = function()
			Profile:Timeline(First, Last, { Threads = 2 } :: any)
		end,
		["Timeline with a name in a list"] = function()
			Profile:Timeline(First, Last, { Timers = { "Render" } } :: any)
		end,
		["Timeline with a switch that is not a boolean"] = function()
			Profile:Timeline(First, Last, { SkipGpu = 1 } :: any)
		end,
	}
	for Name, Call in Calls do
		local Ran, Message = pcall(Call)
		Check(`{Name} throws`, not Ran)
		Check(`{Name} blames the caller`, string.find(tostring(Message), "tests", 1, true) ~= nil, tostring(Message))
	end
end

CheckHashVectors()
CheckDoubleVectors()
CheckCapture("capture", "capture.gprx")
CheckCapture("live", "live.gprx")
CheckCapture("capture", "capture.lz4.gprx")
CheckCapture("capture", "capture.base64.gprx")
CheckCapture("capture", "capture.x.html")
CheckCapture("capture", "capture.body.txt")
CheckDamagedIndex()
CheckBadInput()
CheckWrongArguments()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
