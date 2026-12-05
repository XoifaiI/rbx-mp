--[=[
	LZ4 tests: frames written by the reference lz4 library (scripts/lz4_vectors.py), linked and independent
	blocks, every block size, checksums, stored content sizes and incompressible data, each decoded at an
	offset between guard bytes. Then frames that are cut short, damaged or too big for the room given, which
	must not be written past

	Run from the project root: zune run tests/LZ4.luau
--]=]

local LZ4 = require("../src/LZ4")

local CASES = {
	"empty",
	"one_byte",
	"short_text",
	"linked_text",
	"independent_text",
	"linked_256k",
	"noise",
	"runs",
	"checksums",
	"high_compression",
}
local GUARD = 0xA5
local LEAD = 13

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

local function Fixture(Name: string): buffer
	return zune.fs.readFile(`tests/fixtures/lz4/{Name}`, true) :: buffer
end

local function Padded(Data: buffer): buffer
	local Copy = buffer.create(buffer.len(Data) + 2 * LEAD)
	buffer.fill(Copy, 0, 0x5A)
	buffer.copy(Copy, LEAD, Data)
	return Copy
end

local function FirstDifference(Output: buffer, At: number, Expected: buffer): number?
	for Index = 0, buffer.len(Expected) - 1 do
		if buffer.readu8(Output, At + Index) ~= buffer.readu8(Expected, Index) then
			return Index
		end
	end
	return nil
end

local function GuardsHold(Output: buffer, Written: number): boolean
	for Index = 0, LEAD - 1 do
		if buffer.readu8(Output, Index) ~= GUARD or buffer.readu8(Output, LEAD + Written + Index) ~= GUARD then
			return false
		end
	end
	return true
end

local function CheckReferenceFrames()
	for _, Name in CASES do
		local Frame = Padded(Fixture(`{Name}.lz4`))
		local Expected = Fixture(`{Name}.bin`)
		local Size = buffer.len(Expected)
		local Output = buffer.create(Size + 2 * LEAD)
		buffer.fill(Output, 0, GUARD)

		local Written, Problem = LZ4.DecodeFrame(Frame, LEAD, buffer.len(Frame) - 2 * LEAD, Output, LEAD, Size)
		Check(`{Name} decodes`, Written == Size, Problem or `{Written} bytes`)
		Check(
			`{Name} matches`,
			FirstDifference(Output, LEAD, Expected) == nil,
			`differs at {FirstDifference(Output, LEAD, Expected)}`
		)
		Check(`{Name} stays inside its room`, GuardsHold(Output, Size))
	end
end

local function CheckBadFrames()
	local Frame = Fixture("linked_text.lz4")
	local Size = buffer.len(Fixture("linked_text.bin"))
	local Length = buffer.len(Frame)
	local Output = buffer.create(Size)

	local Written, Problem = LZ4.DecodeFrame(Frame, 0, Length, Output, 0, Size - 1)
	Check("too little room is a problem", Written == nil and Problem ~= nil, Problem)

	for _, Cut in { 3, 6, 12, 500, Length - 4, Length - 1 } do
		local Short, Reason = LZ4.DecodeFrame(Frame, 0, Cut, Output, 0, Size)
		Check(`frame cut to {Cut} bytes is a problem`, Short == nil and Reason ~= nil, Reason)
	end

	local NotFrame = buffer.fromstring("not an lz4 frame at all")
	Check("wrong magic is a problem", LZ4.DecodeFrame(NotFrame, 0, buffer.len(NotFrame), Output, 0, Size) == nil)

	local Damaged = buffer.create(Length)
	buffer.copy(Damaged, 0, Frame)
	buffer.writeu8(Damaged, 4, bit32.bor(buffer.readu8(Damaged, 4), 0x01))
	local _, Dictionary = LZ4.DecodeFrame(Damaged, 0, Length, Output, 0, Size)
	Check(
		"a dictionary frame is refused",
		Dictionary ~= nil and string.find(Dictionary, "dictionary", 1, true) ~= nil,
		Dictionary
	)

	local FarBack = buffer.fromstring("\x04\x22\x4D\x18\x60\x40\x82\x06\x00\x00\x00\x10\x41\x09\x00\x00\x00\x00\x00")
	local _, TooFar = LZ4.DecodeFrame(FarBack, 0, buffer.len(FarBack), Output, 0, Size)
	Check("a match reaching before the frame is a problem", TooFar ~= nil, TooFar)

	local HalfOffset = buffer.fromstring("\x04\x22\x4D\x18\x60\x40\x82\x03\x00\x00\x00\x10\x41\x01\x00\x00\x00\x00")
	local _, Half = LZ4.DecodeFrame(HalfOffset, 0, buffer.len(HalfOffset), Output, 0, Size)
	Check("a block ending inside an offset is a problem", Half ~= nil, Half)
end

local function CheckRoomTooSmall()
	for _, Name in { "linked_text", "runs" } do
		local Frame = Fixture(`{Name}.lz4`)
		local Size = buffer.len(Fixture(`{Name}.bin`))
		for Short = 1, 64 do
			local Room = Size - Short
			local Output = buffer.create(Room + LEAD)
			buffer.fill(Output, 0, GUARD)

			local Written = LZ4.DecodeFrame(Frame, 0, buffer.len(Frame), Output, 0, Room)
			local Untouched = true
			for Index = Room, Room + LEAD - 1 do
				Untouched = Untouched and buffer.readu8(Output, Index) == GUARD
			end
			Check(`{Name} in a room {Short} bytes short is a problem`, Written == nil)
			Check(`{Name} in a room {Short} bytes short is not written past`, Untouched)
		end
	end
end

local function CheckWrongContentSize()
	local Frame = Fixture("checksums.lz4")
	local Length = buffer.len(Frame)
	local Size = buffer.len(Fixture("checksums.bin"))
	local Changed = buffer.create(Length)
	buffer.copy(Changed, 0, Frame)
	buffer.writeu32(Changed, 6, Size + 1)
	local Output = buffer.create(Size + 8)

	local Written, Problem = LZ4.DecodeFrame(Changed, 0, Length, Output, 0, Size + 8)
	Check("a content size that disagrees is a problem", Written == nil and Problem ~= nil, Problem)
end

CheckReferenceFrames()
CheckBadFrames()
CheckRoomTooSmall()
CheckWrongContentSize()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
