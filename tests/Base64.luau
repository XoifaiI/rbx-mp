--[=[
	Base64 tests: the RFC 4648 vectors, then every length up to 300 and a few large ones against a slow
	character by character decoder written here, each read from an offset and written between guard bytes.
	Then text that is not Base64: bad lengths, characters outside the alphabet, padding in the middle and
	unused bits left set

	Run from the project root: zune run tests/Base64.luau
--]=]

local Base64 = require("../src/Base64")

local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local GUARD = 0xA5
local LEAD = 7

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

local function Encode(Bytes: string): string
	local Parts = {}
	for Index = 1, #Bytes, 3 do
		local A, B, C = string.byte(Bytes, Index, Index + 2)
		local Word = A * 65536 + (B or 0) * 256 + (C or 0)
		local Count = if C then 4 elseif B then 3 else 2
		for Position = 1, 4 do
			local Sextet = (Word // 64 ^ (4 - Position)) % 64
			table.insert(Parts, if Position <= Count then string.sub(ALPHABET, Sextet + 1, Sextet + 1) else "=")
		end
	end
	return table.concat(Parts)
end

local function Decode(Text: string): string?
	if #Text % 4 ~= 0 then
		return nil
	end
	local Bytes = {}
	for Index = 1, #Text, 4 do
		local Word = 0
		local Padding = 0
		for Position = 0, 3 do
			local Character = string.sub(Text, Index + Position, Index + Position)
			if Character == "=" and Index + 4 > #Text and Position >= 2 then
				Padding += 1
				Word *= 64
				continue
			end
			local Found = string.find(ALPHABET, Character, 1, true)
			if not Found or Padding > 0 then
				return nil
			end
			Word = Word * 64 + Found - 1
		end
		if Padding == 2 and Word % 65536 ~= 0 or Padding == 1 and Word % 256 ~= 0 then
			return nil
		end
		local Decoded = string.char(Word // 65536, Word // 256 % 256, Word % 256)
		table.insert(Bytes, string.sub(Decoded, 1, 3 - Padding))
	end
	return table.concat(Bytes)
end

local function DecodeAt(Text: string): string?
	local Input = buffer.create(#Text + 2 * LEAD)
	buffer.fill(Input, 0, (string.byte("A")))
	buffer.writestring(Input, LEAD, Text)
	local Room = #Text // 4 * 3
	local Output = buffer.create(Room + 2 * LEAD)
	buffer.fill(Output, 0, GUARD)

	local Written = Base64.Decode(Input, LEAD, #Text, Output, LEAD)
	if not Written then
		return nil
	end
	for Index = 0, LEAD - 1 do
		if buffer.readu8(Output, Index) ~= GUARD or buffer.readu8(Output, LEAD + Room + Index) ~= GUARD then
			return "wrote outside its room"
		end
	end
	return buffer.readstring(Output, LEAD, Written)
end

local function CheckVectors()
	local VECTORS = {
		{ "", "" },
		{ "f", "Zg==" },
		{ "fo", "Zm8=" },
		{ "foo", "Zm9v" },
		{ "foob", "Zm9vYg==" },
		{ "fooba", "Zm9vYmE=" },
		{ "foobar", "Zm9vYmFy" },
	}
	for _, Vector in VECTORS do
		Check(`RFC 4648 "{Vector[1]}"`, DecodeAt(Vector[2]) == Vector[1], DecodeAt(Vector[2]))
	end
end

local function CheckAgainstSlowDecoder()
	math.randomseed(41)
	local Lengths = {}
	for Length = 0, 300 do
		table.insert(Lengths, Length)
	end
	table.insert(Lengths, 4095)
	table.insert(Lengths, 70000)

	for _, Length in Lengths do
		local Bytes = table.create(Length)
		for Index = 1, Length do
			Bytes[Index] = string.char(math.random(0, 255))
		end
		local Original = table.concat(Bytes)
		local Text = Encode(Original)
		Check(`slow decoder agrees at {Length}`, Decode(Text) == Original)
		Check(`length {Length}`, DecodeAt(Text) == Original)
	end
end

local function CheckNotBase64()
	local Long = string.rep("QUJD", 40)
	local CASES = {
		{ "length not a multiple of 4", "Zm9vY" },
		{ "a character above z", "Zm9v" .. string.rep("{", 4) },
		{ "a high byte", "Zm\xFFv" },
		{ "a high byte in the body", Long .. "\xFF" .. string.sub(Long, 2) },
		{ "a character below z that is not in the alphabet", Long .. "Q-JD" .. Long },
		{ "padding in the body", "Zm==Zm9v" },
		{ "three padding characters", "Z===" },
		{ "unused bits set before two padding characters", "Zh==" },
		{ "unused bits set before one padding character", "Zm9=" },
	}
	for _, Case in CASES do
		Check(Case[1], DecodeAt(Case[2]) == nil and Decode(Case[2]) == nil, DecodeAt(Case[2]))
	end
end

CheckVectors()
CheckAgainstSlowDecoder()
CheckNotBase64()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
