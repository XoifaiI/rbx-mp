--!strict
--!optimize 2

--[=[
	Tracks: finds the tracks and segments of a streamed capture from their marker blocks, in the container's
	block order, as LibMP does. A finish marker belongs to the last segment, or the last track, begun before it;
	a segment begun before any track opens an unnamed one. A segment covers the blocks from its start marker to
	its finish marker, and one not finished yet has no stop time, last frame or markers, and covers only its
	start marker. A track with no segments covers its own markers. A capture that is not a stream has no tracks,
	which Container shows by keeping no marker's first metadata word

	Return type: the Tracks module table
	Example usage:
		local Found = Tracks.Scan(Blocks)
		print(#Found, Found[1].Segments[1].FrameIdBegin)
--]=]

local Container = require("./Container")

type Container = Container.Container

export type AppType = "Unknown" | "Client" | "Studio" | "Server"

export type Segment = {
	read TimestampStart: number,
	read TimestampStop: number?,
	read FrameIdBegin: number,
	read FrameIdEnd: number?,
	read FrameAbsoluteIdBegin: number,
	read Markers: number?,
	read FirstBlock: number,
	read LastBlock: number,
}

export type Track = {
	read AppType: AppType,
	read TimestampStart: number?,
	read TimestampStop: number?,
	read Segments: { Segment },
	read FirstBlock: number,
	read LastBlock: number,
}

type Span = {
	Start: number,
	Finish: number?,
}

type TrackSpans = {
	Start: number?,
	Finish: number?,
	Segments: { Span },
}

local TRACK_START = 2070
local TRACK_FINISH = 2071
local SEGMENT_START = 2080
local SEGMENT_FINISH = 2081
local HIGH_WORD = 2 ^ 32

local APP_TYPES: { AppType } = { "Client", "Studio", "Server" }
local NO_TRACKS = table.freeze({} :: { Track })

local Tracks = {}

local function FindSpans(Blocks: Container): { TrackSpans }
	local Found: { TrackSpans } = {}
	for Position, Id in Blocks.Order do
		local BlockType = Blocks.BlockType[Id]
		local Last = Found[#Found]
		if BlockType == TRACK_START then
			table.insert(Found, { Start = Position, Finish = nil, Segments = {} })
		elseif BlockType == SEGMENT_START then
			local Owner: TrackSpans = Last or { Start = nil, Finish = nil, Segments = {} }
			if not Last then
				table.insert(Found, Owner)
			end
			table.insert(Owner.Segments, { Start = Position, Finish = nil })
		elseif BlockType == TRACK_FINISH and Last then
			Last.Finish = Position
		elseif BlockType == SEGMENT_FINISH and Last and #Last.Segments > 0 then
			Last.Segments[#Last.Segments].Finish = Position
		end
	end
	return Found
end

local function Timestamp(Blocks: Container, Id: number): number
	return Blocks.Metadata1Low[Id] + Blocks.Metadata1High[Id] * HIGH_WORD
end

local function SegmentOf(Blocks: Container, Span: Span): Segment
	local Start = Blocks.Order[Span.Start]
	local Finish = if Span.Finish then Blocks.Order[Span.Finish] else nil
	return table.freeze({
		TimestampStart = Timestamp(Blocks, Start),
		TimestampStop = if Finish then Timestamp(Blocks, Finish) else nil,
		FrameIdBegin = Blocks.Metadata0Low[Start],
		FrameIdEnd = if Finish then Blocks.Metadata0Low[Finish] else nil,
		FrameAbsoluteIdBegin = Blocks.Metadata0High[Start],
		Markers = if Finish then Blocks.Metadata0High[Finish] else nil,
		FirstBlock = Span.Start,
		LastBlock = Span.Finish or Span.Start,
	})
end

local function AppTypeOf(Blocks: Container, Position: number?): AppType
	if not Position then
		return "Unknown"
	end
	local Code = bit32.band(Blocks.Metadata0Low[Blocks.Order[Position]], 0xFF)
	return APP_TYPES[Code] or "Unknown"
end

function Tracks.Scan(Blocks: Container): { Track }
	if next(Blocks.Metadata0Low) == nil then
		return NO_TRACKS
	end
	local Every = FindSpans(Blocks)

	local Found: { Track } = {}
	for _, Spans in Every do
		local Segments: { Segment } = {}
		for _, Span in Spans.Segments do
			table.insert(Segments, SegmentOf(Blocks, Span))
		end

		local Start = Spans.Start or 1
		local First = Segments[1]
		local Last = Segments[#Segments]
		table.insert(
			Found,
			table.freeze({
				AppType = AppTypeOf(Blocks, Spans.Start),
				TimestampStart = if First then First.TimestampStart else nil,
				TimestampStop = if Last then Last.TimestampStop else nil,
				Segments = table.freeze(Segments),
				FirstBlock = Start,
				LastBlock = Spans.Finish or Start,
			})
		)
	end
	return table.freeze(Found)
end

return Tracks
