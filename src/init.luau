--!strict
--!optimize 2

--[=[
	MicroProfile: reads MicroProfiler data in plain Luau, LibMP without its WebAssembly. Opens a capture in any
	container form, a .x.html dump included, and answers what LibMP's Session does: frames, timers, threads,
	groups and counters, found by id or by name mask, label text, the platform, place and time samples, the
	timeline of a range of frames, and LibMP's log and counter iterators. Control drives the profiler and
	copies out its slots. Lookups go through the capture's own hash tables, and each descriptor and label text
	is read once and kept

	A streamed capture holds tracks of segments, and every answer but the track list comes from the segment
	selected, the first one when the capture is opened. Selecting another reads its frame range and tick rates
	again and forgets every kept descriptor and label; a segment with no frames cannot be selected

	Return type: the MicroProfile module table
	Example usage:
		local Profile = assert(MicroProfile.Open(assert(MicroProfile.Control.Capture())))
		local Found = assert(Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, { SkipGpu = true }))
		local Layout = MicroProfile.ScopeLayout
		print(Profile:Timer(buffer.readu32(Found.Scopes, Layout.Timer)).Name, buffer.readf64(Found.Scopes, Layout.Duration))
--]=]

local Container = require("@self/Container")
local Control = require("@self/Control")
local CounterIterator = require("@self/CounterIterator")
local Descriptors = require("@self/Descriptors")
local Filter = require("@self/Filter")
local FlatBuffers = require("@self/FlatBuffers")
local KVStore = require("@self/KVStore")
local Labels = require("@self/Labels")
local LogIterator = require("@self/LogIterator")
local Masks = require("@self/Masks")
local Selection = require("@self/Selection")
local Stores = require("@self/Stores")
local Timeline = require("@self/Timeline")
local Tracks = require("@self/Tracks")

type Container = Container.Container
type Stores = Stores.Stores

export type Format = Control.Format
export type ThreadLog = Timeline.ThreadLog
export type Timeline = Timeline.Timeline
export type Filter = Filter.Filter
export type Frame = Descriptors.Frame
export type Timer = Descriptors.Timer
export type Thread = Descriptors.Thread
export type Group = Descriptors.Group
export type Counter = Descriptors.Counter
export type Samples = KVStore.Samples
export type Track = Tracks.Track
export type Segment = Tracks.Segment
export type AppType = Tracks.AppType
export type LogIterator = LogIterator.LogIterator
export type LogIteratorConfig = LogIterator.Config
export type LogIteratorState = LogIterator.State
export type CounterIterator = CounterIterator.CounterIterator
export type CounterIteratorState = CounterIterator.State

type ProfileImpl = {
	__index: ProfileImpl,
	Frame: (self: Profile, Id: number) -> Frame?,
	ThreadLogs: (self: Profile, FrameId: number) -> { ThreadLog }?,
	Timer: (self: Profile, Id: number) -> Timer?,
	Thread: (self: Profile, Id: number) -> Thread?,
	Group: (self: Profile, Id: number) -> Group?,
	Counter: (self: Profile, Id: number) -> Counter?,
	TimerIds: (self: Profile) -> { number },
	ThreadIds: (self: Profile) -> { number },
	GroupCount: (self: Profile) -> number,
	CounterIds: (self: Profile) -> { number },
	TimerIdsInGroup: (self: Profile, GroupId: number) -> { number },
	CounterSamples: (self: Profile, Id: number) -> (Samples?, string?),
	LastCounterSample: (self: Profile, Id: number) -> (number?, number?),
	PlaceIdSamples: (self: Profile) -> (Samples?, string?),
	UtcTimestampSamples: (self: Profile) -> (Samples?, string?),
	PlatformInfo: (self: Profile) -> string?,
	Label: (self: Profile, Offset: number) -> string?,
	FindTimerIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindThreadIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindGroupIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindCounterIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindTimerIdsByGroupName: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindTimerId: (self: Profile, Mask: string, CaseSensitive: boolean?) -> number?,
	FindThreadId: (self: Profile, Mask: string, CaseSensitive: boolean?) -> number?,
	FindGroupId: (self: Profile, Mask: string, CaseSensitive: boolean?) -> number?,
	FindCounterId: (self: Profile, Mask: string, CaseSensitive: boolean?) -> number?,
	Timeline: (self: Profile, First: number, Last: number, Filter: Filter?) -> (Timeline?, string?),
	LogIterator: (self: Profile, Config: LogIterator.Config?) -> LogIterator,
	CounterIterator: (self: Profile, Roots: { number }?) -> CounterIterator,
	SelectTrack: (self: Profile, Index: number) -> (boolean, string?),
	SelectSegment: (self: Profile, Index: number) -> (boolean, string?),
}

export type Profile = setmetatable<{
	Blocks: Container,
	Tracks: { Track },
	SelectedTrack: number?,
	SelectedSegment: number?,
	Stores: Stores,
	FirstFrame: number,
	LastFrame: number,
	TickToMsCpu: number,
	TickToMsGpu: number,
	GpuThread: number,
	Frames: { [number]: Frame },
	Timers: { [number]: Timer },
	Threads: { [number]: Thread },
	Groups: { [number]: Group },
	Counters: { [number]: Counter },
	LabelRegions: { Labels.Region }?,
	LabelTexts: { [number]: string },
}, ProfileImpl>

local SHORT_TERM = Stores.Kind.ShortTerm
local LONG_TERM = Stores.Kind.LongTerm
local COUNTERS = Stores.Kind.Counters

local GENERAL_INFO = 2
local COUNTER_IDS = 10
local COUNTER_DESC = 11
local GROUP_ID_MAX = 12
local GROUP_DESC = 13
local TIMER_IDS = 14
local TIMER_DESC = 15
local THREAD_IDS = 16
local THREAD_DESC = 17
local FRAME_DESC = 32
local LABEL_REGIONS = 42
local COUNTER_SAMPLES = 50
local PLACE_ID_SAMPLES = 51
local UTC_TIMESTAMP_SAMPLES = 52
local WORDS_PER_SAMPLE = 3

local Profile = {} :: ProfileImpl
Profile.__index = Profile

local MicroProfile = {}

MicroProfile.ScopeLayout = Timeline.ScopeLayout
MicroProfile.LabelLayout = Timeline.LabelLayout
MicroProfile.EventLayout = Timeline.EventLayout
MicroProfile.SampleAtFrame = KVStore.SampleAtFrame
MicroProfile.Control = Control
function MicroProfile.ClearCaches()
	require("@self/Base64").ClearCaches()
end

local function Described<T>(
	self: Profile,
	Known: { [number]: T },
	Operation: number,
	Id: number,
	Decode: (Data: buffer, At: number) -> T
): T?
	local Found = Known[Id]
	if Found ~= nil then
		return Found
	end

	local At = Stores.Table(self.Stores, LONG_TERM, Stores.IdKey(Operation, Id))
	if not At then
		return nil
	end
	local Decoded = Decode(self.Blocks.Data, At)
	Known[Id] = Decoded
	return Decoded
end

function Profile.Frame(self: Profile, Id: number): Frame?
	local Known = self.Frames[Id]
	if Known then
		return Known
	end

	local At = Stores.FrameTable(self.Stores, Stores.IdKey(FRAME_DESC, Id), Id)
	if not At then
		return nil
	end
	local Frame = Descriptors.Frame(self.Blocks.Data, At)
	self.Frames[Id] = Frame
	return Frame
end

function Profile.ThreadLogs(self: Profile, FrameId: number): { ThreadLog }?
	local Frame = self:Frame(FrameId)
	if not Frame then
		return nil
	end
	return Timeline.ReadLogs(self.Blocks.Data, Frame)
end

function Profile.Timer(self: Profile, Id: number): Timer?
	return Described(self, self.Timers, TIMER_DESC, Id, Descriptors.Timer)
end

function Profile.Thread(self: Profile, Id: number): Thread?
	return Described(self, self.Threads, THREAD_DESC, Id, Descriptors.Thread)
end

function Profile.Group(self: Profile, Id: number): Group?
	return Described(self, self.Groups, GROUP_DESC, Id, Descriptors.Group)
end

function Profile.Counter(self: Profile, Id: number): Counter?
	return Described(self, self.Counters, COUNTER_DESC, Id, Descriptors.Counter)
end

function Profile.TimerIds(self: Profile): { number }
	return Stores.GetAll(self.Stores, LONG_TERM, Stores.Key(TIMER_IDS))
end

function Profile.ThreadIds(self: Profile): { number }
	return Stores.GetAll(self.Stores, LONG_TERM, Stores.Key(THREAD_IDS))
end

function Profile.GroupCount(self: Profile): number
	return Stores.Get(self.Stores, LONG_TERM, Stores.Key(GROUP_ID_MAX)) or 0
end

function Profile.CounterIds(self: Profile): { number }
	return Stores.GetAll(self.Stores, LONG_TERM, Stores.Key(COUNTER_IDS))
end

function Profile.TimerIdsInGroup(self: Profile, GroupId: number): { number }
	local Found = {}
	for _, Id in self:TimerIds() do
		local Timer = self:Timer(Id)
		if Timer and Timer.GroupId == GroupId then
			table.insert(Found, Id)
		end
	end
	return Found
end

local function SamplesOf(Words: { number }, IsDouble: boolean, Owner: string): (Samples?, string?)
	local Found, Problem = KVStore.Samples(Words, IsDouble)
	if not Found then
		return nil, `{Owner} {Problem}`
	end
	return Found, nil
end

function Profile.CounterSamples(self: Profile, Id: number): (Samples?, string?)
	local Words = Stores.GetAll(self.Stores, COUNTERS, Stores.IdKey(COUNTER_SAMPLES, Id))
	return SamplesOf(Words, true, `counter {Id}`)
end

function Profile.LastCounterSample(self: Profile, Id: number): (number?, number?)
	if type(Id) ~= "number" then
		error(`LastCounterSample takes a counter id, not {Id}`, 2)
	end
	local Words = Stores.GetLatest(self.Stores, COUNTERS, Stores.IdKey(COUNTER_SAMPLES, Id))
	local Count = #Words
	if Count < WORDS_PER_SAMPLE then
		return nil, nil
	end
	return Words[Count - 2], KVStore.Double(Words[Count - 1], Words[Count])
end

function Profile.PlaceIdSamples(self: Profile): (Samples?, string?)
	local Words = Stores.GetAll(self.Stores, SHORT_TERM, Stores.Key(PLACE_ID_SAMPLES))
	return SamplesOf(Words, false, "the place id list")
end

function Profile.UtcTimestampSamples(self: Profile): (Samples?, string?)
	local Words = Stores.GetAll(self.Stores, SHORT_TERM, Stores.Key(UTC_TIMESTAMP_SAMPLES))
	return SamplesOf(Words, false, "the UTC time list")
end

function Profile.PlatformInfo(self: Profile): string?
	local At = Stores.Table(self.Stores, SHORT_TERM, Stores.Key(GENERAL_INFO))
	return if At then FlatBuffers.String(self.Blocks.Data, At, 4) else nil
end

function Profile.Label(self: Profile, Offset: number): string?
	if type(Offset) ~= "number" then
		error(`Label takes a label offset, not {Offset}`, 2)
	end

	local Known = self.LabelTexts[Offset]
	if Known then
		return Known
	end

	local Regions = self.LabelRegions
		or Labels.Regions(self.Blocks, Stores.GetAll(self.Stores, SHORT_TERM, Stores.Key(LABEL_REGIONS)))
	self.LabelRegions = Regions
	local Text = Labels.Text(self.Blocks, Regions, Offset)
	if Text then
		self.LabelTexts[Offset] = Text
	end
	return Text
end

local function IsMask(Mask: unknown, CaseSensitive: unknown): boolean
	return type(Mask) == "string" and (CaseSensitive == nil or type(CaseSensitive) == "boolean")
end

local function NameOf(self: Profile, Describe: (Profile, number) -> { read Name: string }?): (Id: number) -> string?
	return function(Id: number): string?
		local Found = Describe(self, Id)
		return if Found then Found.Name else nil
	end
end

local function GroupIds(self: Profile): { number }
	local Ids = table.create(self:GroupCount()) :: { number }
	for Id = 1, self:GroupCount() do
		Ids[Id] = Id
	end
	return Ids
end

local function FindTimers(self: Profile, Mask: string, CaseSensitive: boolean): { number }
	return Masks.FindNamed(Mask, CaseSensitive, self:TimerIds(), NameOf(self, Profile.Timer))
end

local function FindThreads(self: Profile, Mask: string, CaseSensitive: boolean): { number }
	return Masks.FindNamed(Mask, CaseSensitive, self:ThreadIds(), NameOf(self, Profile.Thread))
end

local function FindGroups(self: Profile, Mask: string, CaseSensitive: boolean): { number }
	return Masks.FindNamed(Mask, CaseSensitive, GroupIds(self), NameOf(self, Profile.Group))
end

local function FindCounters(self: Profile, Mask: string, CaseSensitive: boolean): { number }
	return Masks.FindCounters(Mask, CaseSensitive, self:CounterIds(), function(Id: number): Masks.Node?
		return self:Counter(Id)
	end)
end

local function Finder<T>(Name: string, Find: (Profile, string, boolean) -> T): (Profile, string, boolean?) -> T
	return function(self: Profile, Mask: string, CaseSensitive: boolean?): T
		if not IsMask(Mask, CaseSensitive) then
			error(`{Name} takes a mask string and an optional boolean, not {Mask} and {CaseSensitive}`, 2)
		end
		return Find(self, Mask, CaseSensitive == true)
	end
end

local function FirstOf(Find: (Profile, string, boolean) -> { number }): (Profile, string, boolean) -> number?
	return function(self: Profile, Mask: string, CaseSensitive: boolean): number?
		return Find(self, Mask, CaseSensitive)[1]
	end
end

local function FindTimersByGroup(self: Profile, Mask: string, CaseSensitive: boolean): { number }
	local GroupName = NameOf(self, Profile.Group)
	return Masks.FindNamed(Mask, CaseSensitive, self:TimerIds(), function(Id: number): string?
		local Timer = self:Timer(Id)
		return if Timer then GroupName(Timer.GroupId) else nil
	end)
end

Profile.FindTimerIds = Finder("FindTimerIds", FindTimers)
Profile.FindThreadIds = Finder("FindThreadIds", FindThreads)
Profile.FindGroupIds = Finder("FindGroupIds", FindGroups)
Profile.FindCounterIds = Finder("FindCounterIds", FindCounters)
Profile.FindTimerIdsByGroupName = Finder("FindTimerIdsByGroupName", FindTimersByGroup)
Profile.FindTimerId = Finder("FindTimerId", FirstOf(FindTimers))
Profile.FindThreadId = Finder("FindThreadId", FirstOf(FindThreads))
Profile.FindGroupId = Finder("FindGroupId", FirstOf(FindGroups))
Profile.FindCounterId = Finder("FindCounterId", FirstOf(FindCounters))

local function Bind<A..., R...>(self: Profile, Method: (Profile, A...) -> R...): (A...) -> R...
	return function(...: A...): R...
		return Method(self, ...)
	end
end

function Profile.Timeline(self: Profile, First: number, Last: number, Chosen: Filter?): (Timeline?, string?)
	if type(First) ~= "number" or type(Last) ~= "number" then
		error(`Timeline takes a first and a last frame id, not {First} and {Last}`, 2)
	end
	local Problem = Filter.Problem(Chosen)
	if Problem then
		error(`Timeline {Problem}`, 2)
	end
	if First < self.FirstFrame or Last > self.LastFrame or First > Last then
		return nil,
			`frames {First} to {Last} are not all in the capture, which holds {self.FirstFrame} to {self.LastFrame}`
	end

	local Frames = table.create(Last - First + 1) :: { Timeline.FrameLogs }
	for Id = First, Last do
		local Frame = self:Frame(Id)
		if not Frame then
			return nil, `frame {Id} has no descriptor`
		end
		table.insert(Frames, Frame)
	end

	local Options =
		Filter.Options(Chosen or {}, self.GpuThread, Bind(self, Profile.ThreadIds), Bind(self, Profile.TimerIdsInGroup))
	return Timeline.Walk(self.Blocks, Frames, Options)
end

function Profile.LogIterator(self: Profile, Config: LogIterator.Config?): LogIterator
	local Problem = if Config == nil then nil else LogIterator.Problem(Config)
	if Problem then
		error(`LogIterator {Problem}`, 2)
	end
	return LogIterator.New({
		Blocks = self.Blocks,
		GpuThread = function(): number
			return self.GpuThread
		end,
		FrameRange = function(): (number, number)
			return self.FirstFrame, self.LastFrame
		end,
		Frame = Bind(self, Profile.Frame),
		Label = Bind(self, Profile.Label),
		ThreadIds = Bind(self, Profile.ThreadIds),
		TimerIdsInGroup = Bind(self, Profile.TimerIdsInGroup),
	}, Config or {})
end

function Profile.CounterIterator(self: Profile, Roots: { number }?): CounterIterator
	if Roots ~= nil and type(Roots) ~= "table" then
		error(`CounterIterator takes a list of root counter ids, not {Roots}`, 2)
	end
	return CounterIterator.New({
		CounterIds = Bind(self, Profile.CounterIds),
		Counter = Bind(self, Profile.Counter),
	}, Roots)
end

local function Select(self: Profile, TrackIndex: number, SegmentIndex: number?): (boolean, string?)
	if self.SelectedTrack == TrackIndex and self.SelectedSegment == SegmentIndex then
		return true, nil
	end
	local Chosen, Problem =
		Selection.Read(self.Blocks, Selection.Range(self.Blocks, self.Tracks, TrackIndex, SegmentIndex))
	if not Chosen then
		return false, `track {TrackIndex} segment {SegmentIndex or "(none)"} {Problem}`
	end

	self.SelectedTrack = TrackIndex
	self.SelectedSegment = SegmentIndex
	self.Stores = Chosen.Stores
	self.FirstFrame = Chosen.FirstFrame
	self.LastFrame = Chosen.LastFrame
	self.TickToMsCpu = Chosen.TickToMsCpu
	self.TickToMsGpu = Chosen.TickToMsGpu
	self.GpuThread = Chosen.GpuThread
	self.Frames = {}
	self.Timers = {}
	self.Threads = {}
	self.Groups = {}
	self.Counters = {}
	self.LabelRegions = nil
	self.LabelTexts = {}
	return true, nil
end

local function IsPosition(Value: unknown): boolean
	return type(Value) == "number" and Value == math.floor(Value)
end

function Profile.SelectTrack(self: Profile, Index: number): (boolean, string?)
	if not IsPosition(Index) then
		error(`SelectTrack takes a track number counted from 1, not {Index}`, 2)
	end
	local Track = self.Tracks[Index]
	if not Track then
		return false, `the capture has {#self.Tracks} tracks, so no track {Index}`
	end
	return Select(self, Index, if #Track.Segments > 0 then 1 else nil)
end

function Profile.SelectSegment(self: Profile, Index: number): (boolean, string?)
	if not IsPosition(Index) then
		error(`SelectSegment takes a segment number counted from 1, not {Index}`, 2)
	end
	local TrackIndex = self.SelectedTrack
	if not TrackIndex then
		return false, "the capture has no tracks, so no segments"
	end
	local Segments = self.Tracks[TrackIndex].Segments
	if not Segments[Index] then
		return false, `track {TrackIndex} has {#Segments} segments, so no segment {Index}`
	end
	return Select(self, TrackIndex, Index)
end

function MicroProfile.Open(Data: buffer): (Profile?, string?)
	if typeof(Data) ~= "buffer" then
		error(`MicroProfile.Open takes a buffer, got {typeof(Data)}`, 2)
	end

	local Blocks, Problem = Container.Read(Data)
	if not Blocks then
		return nil, Problem
	end

	local Found = Tracks.Scan(Blocks)
	local TrackIndex = if #Found > 0 then 1 else nil
	local SegmentIndex = if TrackIndex and #Found[TrackIndex].Segments > 0 then 1 else nil
	local Chosen, SelectionProblem = Selection.Read(Blocks, Selection.Range(Blocks, Found, TrackIndex, SegmentIndex))
	if not Chosen then
		return nil, `the capture {SelectionProblem}`
	end

	local self = {
		Blocks = Blocks,
		Tracks = Found,
		SelectedTrack = TrackIndex,
		SelectedSegment = SegmentIndex,
		Stores = Chosen.Stores,
		FirstFrame = Chosen.FirstFrame,
		LastFrame = Chosen.LastFrame,
		TickToMsCpu = Chosen.TickToMsCpu,
		TickToMsGpu = Chosen.TickToMsGpu,
		GpuThread = Chosen.GpuThread,
		Frames = {},
		Timers = {},
		Threads = {},
		Groups = {},
		Counters = {},
		LabelRegions = nil,
		LabelTexts = {},
	}
	return setmetatable(self, Profile) :: Profile, nil
end

return MicroProfile
