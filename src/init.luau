--!strict
--!optimize 2

--[=[
	MicroProfile: reads MicroProfiler data in plain Luau, LibMP without its WebAssembly. Opens a capture in any
	container form, a .x.html dump included, and answers what LibMP's Session does: frames, timers, threads,
	groups and counters, found by id or by name mask, label text, the platform, place and time samples, and the
	timeline of a range of frames, filtered, with its labels and events when asked. Control drives the profiler
	and copies out its slots. Lookups go through the capture's own hash tables, and each descriptor and label
	text is read once and kept

	Return type: the MicroProfile module table
	Example usage:
		local Profile = assert(MicroProfile.Open(assert(MicroProfile.Control.Capture())))
		local Found = assert(Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, { SkipGpu = true }))
		local Layout = MicroProfile.ScopeLayout
		print(Profile:Timer(buffer.readu32(Found.Scopes, Layout.Timer)).Name, buffer.readf64(Found.Scopes, Layout.Duration))
--]=]

local Container = require("@self/Container")
local Control = require("@self/Control")
local Descriptors = require("@self/Descriptors")
local Filter = require("@self/Filter")
local FlatBuffers = require("@self/FlatBuffers")
local KVStore = require("@self/KVStore")
local Labels = require("@self/Labels")
local Masks = require("@self/Masks")
local Stores = require("@self/Stores")
local Timeline = require("@self/Timeline")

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
	PlaceIdSamples: (self: Profile) -> (Samples?, string?),
	UtcTimestampSamples: (self: Profile) -> (Samples?, string?),
	PlatformInfo: (self: Profile) -> string?,
	Label: (self: Profile, Offset: number) -> string?,
	FindTimerIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindThreadIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindGroupIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	FindCounterIds: (self: Profile, Mask: string, CaseSensitive: boolean?) -> { number },
	Timeline: (self: Profile, First: number, Last: number, Filter: Filter?) -> (Timeline?, string?),
}

export type Profile = setmetatable<{
	Blocks: Container,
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

local GLOBAL_DESC = 1
local GENERAL_INFO = 2
local COUNTER_IDS = 10
local COUNTER_DESC = 11
local GROUP_ID_MAX = 12
local GROUP_DESC = 13
local TIMER_IDS = 14
local TIMER_DESC = 15
local THREAD_IDS = 16
local THREAD_DESC = 17
local THREAD_ID_GPU = 18
local FRAME_ID_MIN = 30
local FRAME_ID_MAX = 31
local FRAME_DESC = 32
local LABEL_REGIONS = 42
local COUNTER_SAMPLES = 50
local PLACE_ID_SAMPLES = 51
local UTC_TIMESTAMP_SAMPLES = 52

local Profile = {} :: ProfileImpl
Profile.__index = Profile

local MicroProfile = {}

MicroProfile.ScopeLayout = Timeline.ScopeLayout
MicroProfile.LabelLayout = Timeline.LabelLayout
MicroProfile.EventLayout = Timeline.EventLayout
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

function Profile.FindTimerIds(self: Profile, Mask: string, CaseSensitive: boolean?): { number }
	if not IsMask(Mask, CaseSensitive) then
		error(`FindTimerIds takes a mask string and an optional boolean, not {Mask} and {CaseSensitive}`, 2)
	end
	return Masks.FindNamed(Mask, CaseSensitive == true, self:TimerIds(), function(Id: number): string?
		local Timer = self:Timer(Id)
		return if Timer then Timer.Name else nil
	end)
end

function Profile.FindThreadIds(self: Profile, Mask: string, CaseSensitive: boolean?): { number }
	if not IsMask(Mask, CaseSensitive) then
		error(`FindThreadIds takes a mask string and an optional boolean, not {Mask} and {CaseSensitive}`, 2)
	end
	return Masks.FindNamed(Mask, CaseSensitive == true, self:ThreadIds(), function(Id: number): string?
		local Thread = self:Thread(Id)
		return if Thread then Thread.Name else nil
	end)
end

function Profile.FindGroupIds(self: Profile, Mask: string, CaseSensitive: boolean?): { number }
	if not IsMask(Mask, CaseSensitive) then
		error(`FindGroupIds takes a mask string and an optional boolean, not {Mask} and {CaseSensitive}`, 2)
	end
	local Ids = table.create(self:GroupCount()) :: { number }
	for Id = 1, self:GroupCount() do
		Ids[Id] = Id
	end
	return Masks.FindNamed(Mask, CaseSensitive == true, Ids, function(Id: number): string?
		local Group = self:Group(Id)
		return if Group then Group.Name else nil
	end)
end

function Profile.FindCounterIds(self: Profile, Mask: string, CaseSensitive: boolean?): { number }
	if not IsMask(Mask, CaseSensitive) then
		error(`FindCounterIds takes a mask string and an optional boolean, not {Mask} and {CaseSensitive}`, 2)
	end
	return Masks.FindCounters(Mask, CaseSensitive == true, self:CounterIds(), function(Id: number): Masks.Node?
		return self:Counter(Id)
	end)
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

	local Options = Filter.Options(Chosen or {}, self.GpuThread, function(): { number }
		return self:ThreadIds()
	end, function(GroupId: number): { number }
		return self:TimerIdsInGroup(GroupId)
	end)
	return Timeline.Walk(self.Blocks, Frames, Options)
end

function MicroProfile.Open(Data: buffer): (Profile?, string?)
	if typeof(Data) ~= "buffer" then
		error(`MicroProfile.Open takes a buffer, got {typeof(Data)}`, 2)
	end

	local Blocks, Problem = Container.Read(Data)
	if not Blocks then
		return nil, Problem
	end

	local Found = Stores.Group(Blocks)
	local GlobalLow, GlobalHigh = Stores.Get(Found, SHORT_TERM, Stores.Key(GLOBAL_DESC))
	local GlobalAt = if GlobalLow and GlobalHigh then Container.Locate(Blocks, GlobalLow, GlobalHigh, 8) else nil
	if not GlobalAt then
		return nil, "the capture has no tick rates (GlobalDesc)"
	end

	local FirstFrame = Stores.Get(Found, SHORT_TERM, Stores.Key(FRAME_ID_MIN))
	local LastFrame = Stores.Get(Found, SHORT_TERM, Stores.Key(FRAME_ID_MAX))
	if not FirstFrame or not LastFrame or FirstFrame == 0 or FirstFrame > LastFrame then
		return nil, "the capture holds no frames"
	end

	local self = {
		Blocks = Blocks,
		Stores = Found,
		FirstFrame = FirstFrame,
		LastFrame = LastFrame,
		TickToMsCpu = buffer.readf32(Blocks.Data, GlobalAt),
		TickToMsGpu = buffer.readf32(Blocks.Data, GlobalAt + 4),
		GpuThread = Stores.Get(Found, LONG_TERM, Stores.Key(THREAD_ID_GPU)) or 0,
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
