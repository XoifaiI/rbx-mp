--!strict
--!optimize 2

--[=[
	Selection: what a session reads from the part of a capture it has selected, as LibMP does: the key-value
	stores of that part, its first and last frame, its tick rates and its GPU thread. Range gives the blocks a
	track and segment cover, or the whole capture when it has no tracks; data the stores point to may lie
	anywhere in the capture. Read fails when the part has no tick rates or no frames, as a segment not finished
	yet does

	Return type: the Selection module table
	Example usage:
		local Chosen, Problem = Selection.Read(Blocks, Selection.Range(Blocks, Found, 1, 2))
--]=]

local Container = require("./Container")
local Stores = require("./Stores")
local Tracks = require("./Tracks")

type Container = Container.Container

export type Selection = {
	Stores: Stores.Stores,
	FirstFrame: number,
	LastFrame: number,
	TickToMsCpu: number,
	TickToMsGpu: number,
	GpuThread: number,
}

local SHORT_TERM = Stores.Kind.ShortTerm
local LONG_TERM = Stores.Kind.LongTerm
local GLOBAL_DESC = 1
local THREAD_ID_GPU = 18
local FRAME_ID_MIN = 30
local FRAME_ID_MAX = 31
local GLOBAL_DESC_SIZE = 8

local Selection = {}

function Selection.Range(
	Blocks: Container,
	Found: { Tracks.Track },
	TrackIndex: number?,
	SegmentIndex: number?
): (number, number)
	local Track = if TrackIndex then Found[TrackIndex] else nil
	if not Track then
		return 1, #Blocks.Order
	end
	local Segment = if SegmentIndex then Track.Segments[SegmentIndex] else nil
	if Segment then
		return Segment.FirstBlock, Segment.LastBlock
	end
	return Track.FirstBlock, Track.LastBlock
end

function Selection.Read(Blocks: Container, First: number, Last: number): (Selection?, string?)
	local Found = Stores.Group(Blocks, First, Last)
	local GlobalLow, GlobalHigh = Stores.Get(Found, SHORT_TERM, Stores.Key(GLOBAL_DESC))
	local GlobalAt = if GlobalLow and GlobalHigh
		then Container.Locate(Blocks, GlobalLow, GlobalHigh, GLOBAL_DESC_SIZE)
		else nil
	if not GlobalAt then
		return nil, "has no tick rates (GlobalDesc)"
	end

	local FirstFrame = Stores.Get(Found, SHORT_TERM, Stores.Key(FRAME_ID_MIN))
	local LastFrame = Stores.Get(Found, SHORT_TERM, Stores.Key(FRAME_ID_MAX))
	if not FirstFrame or not LastFrame or FirstFrame == 0 or FirstFrame > LastFrame then
		return nil, "holds no frames"
	end

	return {
		Stores = Found,
		FirstFrame = FirstFrame,
		LastFrame = LastFrame,
		TickToMsCpu = buffer.readf32(Blocks.Data, GlobalAt),
		TickToMsGpu = buffer.readf32(Blocks.Data, GlobalAt + 4),
		GpuThread = Stores.Get(Found, LONG_TERM, Stores.Key(THREAD_ID_GPU)) or 0,
	},
		nil
end

return Selection
