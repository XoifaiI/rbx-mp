--!strict
--!optimize 2

--[=[
	Labels: turns a label's offset into its text, as LibMP does. The engine writes label text into a ring, and
	the capture keeps the visible part as regions, each a range of offsets and the locator of its first byte;
	when the ring has wrapped there are two. The region with the latest start that holds the offset is used,
	and the text runs to the first zero byte within 1024 bytes and within the region. Offset 0 is no label

	Return type: the Labels module table
	Example usage:
		local Regions = Labels.Regions(Blocks, Words)
		local Text = Labels.Text(Blocks, Regions, Offset)
--]=]

local Container = require("./Container")

type Container = Container.Container

export type Region = {
	Start: number,
	Finish: number,
	Low: number,
	High: number,
}

local REGION_SIZE = 24
local FINISH_AT = 8
local LOCATOR_AT = 16
local LONGEST_TEXT = 1024
local HIGH_WORD = 2 ^ 32

local Labels = {}

local function ReadU64(Data: buffer, At: number): number
	return buffer.readu32(Data, At) + buffer.readu32(Data, At + 4) * HIGH_WORD
end

function Labels.Regions(Blocks: Container, Words: { number }): { Region }
	local Data = Blocks.Data
	local Regions: { Region } = {}
	for Index = 1, #Words - 1, 2 do
		local At = Container.Locate(Blocks, Words[Index], Words[Index + 1], REGION_SIZE)
		if not At then
			continue
		end

		local Region = {
			Start = ReadU64(Data, At),
			Finish = ReadU64(Data, At + FINISH_AT),
			Low = buffer.readu32(Data, At + LOCATOR_AT),
			High = buffer.readu32(Data, At + LOCATOR_AT + 4),
		}
		if Region.Start < Region.Finish and (Region.Low ~= 0 or Region.High ~= 0) then
			table.insert(Regions, Region)
		end
	end

	table.sort(Regions, function(First: Region, Second: Region): boolean
		return First.Start < Second.Start
	end)
	return Regions
end

@native
local function ReadText(Data: buffer, At: number, Room: number): string?
	for Ending = At, At + Room - 1 do
		if buffer.readu8(Data, Ending) == 0 then
			return buffer.readstring(Data, At, Ending - At)
		end
	end
	return nil
end

function Labels.Text(Blocks: Container, Regions: { Region }, Offset: number): string?
	if Offset == 0 then
		return nil
	end

	for Index = #Regions, 1, -1 do
		local Region = Regions[Index]
		if Offset < Region.Start or Offset >= Region.Finish then
			continue
		end

		local Room = math.min(Region.Finish - Offset, LONGEST_TEXT)
		local At = Container.LocateAfter(Blocks, Region.Low, Region.High, Offset - Region.Start, Room)
		if not At then
			return nil
		end

		return ReadText(Blocks.Data, At, Room)
	end
	return nil
end

return Labels
