--[=[
	Labels tests: label text from hand-built regions, with the spec's worked examples. Texts packed after one
	another, a ring wrapped into two regions, the longest text that fits in 1024 bytes and one that does not,
	the latest region winning where two overlap, regions that are empty, unlocated or point nowhere, and a
	window that runs past its block

	Run from the project root: zune run tests/Labels.luau
--]=]

local Container = require("../src/Container")
local Labels = require("../src/Labels")

type Container = Container.Container

local BLOCK = 3
local REGIONS_AT = 4096
local BLOCK_SIZE = 4096 + 24 * 12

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

local Data = buffer.create(BLOCK_SIZE)
local Words: { number } = {}

local function Place(At: number, Text: string)
	buffer.writestring(Data, At, Text)
end

local function Region(Start: number, Finish: number, TextAt: number, High: number?)
	local At = REGIONS_AT + (#Words // 2) * 24
	buffer.writeu32(Data, At, Start % 2 ^ 32)
	buffer.writeu32(Data, At + 4, Start // 2 ^ 32)
	buffer.writeu32(Data, At + 8, Finish % 2 ^ 32)
	buffer.writeu32(Data, At + 12, Finish // 2 ^ 32)
	buffer.writeu32(Data, At + 16, TextAt // 8)
	buffer.writeu32(Data, At + 20, High or BLOCK)
	table.insert(Words, At // 8)
	table.insert(Words, BLOCK)
end

Place(64, "alpha\0beta\0gamma\0")
Region(100, 117, 64)
Place(128, "y\0z\0")
Region(65534, 65538, 128)
Place(256, string.rep("a", 1023) .. "\0b")
Region(1000, 2025, 256)
Place(1288, string.rep("c", 1024) .. "\0")
Region(5000, 6025, 1288)
Place(2320, "past\0")
Region(2 ^ 40, 2 ^ 40 + 5, 2320)
Region(7000, 7000, 2320)
Region(8000, 8005, 0, 0)
Region(9000, 9005, 2320, 99)
Place(4000, "edge")
Region(10000, 12000, 4000)
table.insert(Words, 0)
table.insert(Words, 99)

local Blocks: Container = {
	Data = Data,
	Order = { BLOCK },
	PayloadStart = { [BLOCK] = 0 },
	VirtualStart = { [BLOCK] = 0 },
	Size = { [BLOCK] = BLOCK_SIZE },
	StoredSize = {},
	Encoding = {},
	BlockType = { [BLOCK] = 1050 },
	TypeMeta = { [BLOCK] = 1 },
	Metadata0Low = { [BLOCK] = 0 },
	Metadata0High = { [BLOCK] = 0 },
	Metadata1Low = { [BLOCK] = 0 },
	Metadata1High = { [BLOCK] = 0 },
}

local Regions = Labels.Regions(Blocks, Words)

local function Text(Offset: number): string
	return Labels.Text(Blocks, Regions, Offset) or "<nil>"
end

local function CheckRegions()
	Check("bad regions are dropped", #Regions == 7, `{#Regions}`)
	local Sorted = true
	for Index = 2, #Regions do
		Sorted = Sorted and Regions[Index - 1].Start <= Regions[Index].Start
	end
	Check("regions are sorted by start", Sorted)
end

local function CheckTexts()
	Check("first text", Text(100) == "alpha", Text(100))
	Check("second text", Text(106) == "beta", Text(106))
	Check("third text", Text(111) == "gamma", Text(111))
	Check("a middle offset reads the tail", Text(102) == "pha", Text(102))
	Check("wrapped region before the wrap", Text(65534) == "y")
	Check("wrapped region after the wrap", Text(65536) == "z")
	Check("1023 characters fit", Text(1000) == string.rep("a", 1023))
	Check("1024 characters do not", Text(5000) == "<nil>")
	Check("one byte later they fit", Text(5001) == string.rep("c", 1023))
	Check("offsets past 32 bits", Text(2 ^ 40) == "past")
	Check("offset 0 is no label", Text(0) == "<nil>")
	Check("an offset outside every region", Text(50) == "<nil>")
	Check("an offset at a region's end is outside it", Text(117) == "<nil>")
	Check("a window past the block", Text(10000) == "<nil>")
	Check("a region in a missing block", Text(9000) == "<nil>")
end

local function CheckOverlap()
	local Later = { Start = 105, Finish = 120, Low = 64 // 8, High = BLOCK }
	local Overlapping = { Regions[1], Later }
	Check("the region with the later start wins", Labels.Text(Blocks, Overlapping, 106) == "lpha")
	Check("the earlier region still serves its own", Labels.Text(Blocks, Overlapping, 100) == "alpha")
end

CheckRegions()
CheckTexts()
CheckOverlap()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
