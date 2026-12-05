--[=[
	Segment tests: the tracks and segments of a streamed capture, and what each selection answers, are
	compared with what LibMP 1.1 answered (tests/fixtures/stream.json, capture.iterators.json): track and
	segment descriptors, the frame range, the first id a mask finds, timers found by group name, each
	counter's last sample and its sample at each frame. LibMP answers 0 for an id or a field it does not have,
	and the reader nil. Selecting the segment still open, past the end or of a missing track fails and keeps
	the selection, where LibMP selects the open segment and answers nothing. A capture that is not a stream has
	no tracks and answers from all its blocks. The stores at both ends of a range are in it

	Run from the project root: zune run tests/Segments.luau
	Interpreted as well: zune run --no-jit tests/Segments.luau
--]=]

local MicroProfile = require("../src")
local Stores = require("../src/Stores")

local fs = zune.fs
local json = zune.serde.json

local FIXTURES = "tests/fixtures/"
local APP_TYPES = { [0] = "Unknown", "Client", "Studio", "Server" }
local SEGMENT_FIELDS =
	{ "TimestampStart", "TimestampStop", "FrameIdBegin", "FrameIdEnd", "FrameAbsoluteIdBegin", "Markers" }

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

local function List(Ids: { number }): string
	return table.concat(Ids, ",")
end

local function CheckTracks(Profile: MicroProfile.Profile, Expected: any)
	Check("track count", #Profile.Tracks == #Expected, `{#Profile.Tracks} vs {#Expected}`)
	for Index, Wanted in Expected do
		local Track = Profile.Tracks[Index]
		if not Track then
			continue
		end
		Check(`track {Index} app type`, Track.AppType == APP_TYPES[Wanted.AppType], Track.AppType)
		Check(`track {Index} start`, (Track.TimestampStart or 0) == Wanted.TimestampStart)
		Check(`track {Index} stop`, (Track.TimestampStop or 0) == Wanted.TimestampStop)
		Check(`track {Index} segment count`, #Track.Segments == #Wanted.Segments)
		for Position, Segment in Wanted.Segments do
			local Mine = Track.Segments[Position] :: any
			for _, Field in SEGMENT_FIELDS do
				local Got = if Mine then Mine[Field] or 0 else nil
				Check(`track {Index} segment {Position} {Field}`, Got == Segment[Field], `{Got} vs {Segment[Field]}`)
			end
		end
	end
end

local function CheckFinds(Name: string, Profile: MicroProfile.Profile, Answers: any)
	for _, Find in Answers.Finds do
		local Mask, Case = Find.Mask, Find.CaseSensitive
		local Tag = `{Name} '{Mask}'{if Case then " case sensitive" else ""}`
		Check(`{Tag} timer`, (Profile:FindTimerId(Mask, Case) or 0) == Find.Timer)
		Check(`{Tag} thread`, (Profile:FindThreadId(Mask, Case) or 0) == Find.Thread)
		Check(`{Tag} group`, (Profile:FindGroupId(Mask, Case) or 0) == Find.Group)
		local ByGroup = List(Profile:FindTimerIdsByGroupName(Mask, Case))
		Check(`{Tag} timers by group name`, ByGroup == List(Find.ByGroupName), ByGroup)
	end
	for _, Find in Answers.CounterFinds do
		Check(`{Name} counter '{Find.Mask}'`, (Profile:FindCounterId(Find.Mask) or 0) == Find.Counter)
	end
end

local function CheckSamples(Name: string, Profile: MicroProfile.Profile, Answers: any)
	local Wrong = 0
	for _, Last in Answers.LastSamples do
		local FrameId, Value = Profile:LastCounterSample(Last.Id)
		if FrameId ~= Last.FrameId or Value ~= Last.Value then
			Wrong += 1
		end
	end
	Check(`{Name} last counter samples`, Wrong == 0, `{Wrong} of {#Answers.LastSamples} differ`)

	Wrong = 0
	for _, Counter in Answers.AtFrame do
		local Samples = assert(Profile:CounterSamples(Counter.Id))
		for _, Sample in Counter.Samples do
			if MicroProfile.SampleAtFrame(Samples, Sample.FrameId) ~= Sample.Value then
				Wrong += 1
			end
		end
	end
	Check(`{Name} samples by frame`, Wrong == 0, `{Wrong} differ`)
end

local function CheckSelection(Name: string, Profile: MicroProfile.Profile, Answers: any)
	Check(`{Name} first frame`, Profile.FirstFrame == Answers.FirstFrame, `{Profile.FirstFrame}`)
	Check(`{Name} last frame`, Profile.LastFrame == Answers.LastFrame, `{Profile.LastFrame}`)
	Check(`{Name} gpu thread`, Profile.GpuThread == Answers.GpuThread)
	CheckFinds(Name, Profile, Answers)
	CheckSamples(Name, Profile, Answers)
end

local function CheckStream()
	local Expected = json.decode(buffer.tostring(ReadFixture("stream.json")))
	local Profile = assert(MicroProfile.Open(ReadFixture("stream.gprx")))
	CheckTracks(Profile, Expected.Tracks)
	Check("opens on the first segment", Profile.SelectedTrack == 1 and Profile.SelectedSegment == 1)

	local Open = Profile.Tracks[1].Segments[3]
	Check("the open segment has no end", Open.TimestampStop == nil and Open.FrameIdEnd == nil and Open.Markers == nil)

	for _, Selection in Expected.Answers do
		local Selected, Problem = Profile:SelectSegment(Selection.Segment)
		Check(`select segment {Selection.Segment}`, Selected, Problem)
		Check(`segment {Selection.Segment} is selected`, Profile.SelectedSegment == Selection.Segment)
		CheckSelection(`segment {Selection.Segment}`, Profile, Selection.Answers)
	end

	local Before = Profile.FirstFrame
	local Selected, Problem = Profile:SelectSegment(3)
	Check("the open segment cannot be selected", not Selected and Problem ~= nil)
	Check("a failed selection keeps the last", Profile.SelectedSegment == 2 and Profile.FirstFrame == Before)
	Check("no segment past the last", not Profile:SelectSegment(4))
	local Zero, Reason = Profile:SelectSegment(0)
	Check("no segment 0", not Zero and string.find(Reason or "", "no segment 0", 1, true) ~= nil, Reason)
	Check("no track past the last", not Profile:SelectTrack(2))
	Check("selecting a track selects its first segment", Profile:SelectTrack(1) and Profile.SelectedSegment == 1)
	CheckSelection("track 1 again", Profile, Expected.Answers[1].Answers)
	Check("selecting the same segment again", Profile:SelectSegment(1) and Profile.SelectedSegment == 1)
end

local function CheckNotStream()
	local Expected = json.decode(buffer.tostring(ReadFixture("capture.iterators.json")))
	local Profile = assert(MicroProfile.Open(ReadFixture("capture.gprx")))
	Check("a capture has no tracks", #Profile.Tracks == 0 and #Expected.Tracks == 0)
	Check("nothing is selected", Profile.SelectedTrack == nil and Profile.SelectedSegment == nil)
	Check("no segment to select", not Profile:SelectSegment(1))
	Check("no track to select", not Profile:SelectTrack(1))
	CheckSelection("capture", Profile, Expected.Answers[1].Answers)
	Check("no last sample of a missing counter", Profile:LastCounterSample(0xFFFFFF) == nil)
end

local function CheckStoreRange()
	local Order = { 11, 12, 13, 14 }
	local Blocks = {
		Data = buffer.create(0),
		Order = Order,
		PayloadStart = {},
		VirtualStart = {},
		Size = {},
		StoredSize = {},
		Encoding = {},
		BlockType = { [11] = 1070, [12] = 2080, [13] = 1070, [14] = 1070 },
		TypeMeta = { [11] = 2, [12] = 0, [13] = 2, [14] = 2 },
		Metadata0Low = {},
		Metadata0High = {},
		Metadata1Low = {},
		Metadata1High = {},
	}
	local Found = Stores.Group(Blocks, 1, 3).ByKind[Stores.Kind.LongTerm]
	Check("a range holds the stores on both its ends", List(Found or {}) == "11,13", List(Found or {}))
end

CheckStream()
CheckNotStream()
CheckStoreRange()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
