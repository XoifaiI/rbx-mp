--!strict
--!optimize 2

--[=[
	Base64: decodes standard padded Base64 held in part of one buffer into part of another. Its two lookup
	tables, about 250 KB, are built by the first decode and kept until ClearCaches

	Return type: the Base64 module table
	Example usage:
		local Written = Base64.Decode(Text, Start, Length, Output, OutputStart)
--]=]

local PADDING = 61
local INVALID_ENTRY = 0x80000000
local INVALID_SEXTET = 255
local HIGHEST_CHARACTER = 122
local TABLE_SIZE = (HIGHEST_CHARACTER * 256 + HIGHEST_CHARACTER + 1) * 4
local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local SEXTET_OF: buffer = buffer.create(256)
buffer.fill(SEXTET_OF, 0, INVALID_SEXTET)
for Index = 0, 63 do
	buffer.writeu8(SEXTET_OF, string.byte(ALPHABET, Index + 1), Index)
end

local Cache = {
	HighPairs = nil :: buffer?,
	LowPairs = nil :: buffer?,
}

local Base64 = {}

local function BuildPairTables(): (buffer, buffer)
	local High = buffer.create(TABLE_SIZE)
	local Low = buffer.create(TABLE_SIZE)
	for Key = 0, TABLE_SIZE - 4, 4 do
		buffer.writeu32(High, Key, INVALID_ENTRY)
		buffer.writeu32(Low, Key, INVALID_ENTRY)
	end

	for Second = 0, HIGHEST_CHARACTER do
		local SecondSextet = buffer.readu8(SEXTET_OF, Second)
		if SecondSextet >= 64 then
			continue
		end
		for First = 0, HIGHEST_CHARACTER do
			local FirstSextet = buffer.readu8(SEXTET_OF, First)
			if FirstSextet >= 64 then
				continue
			end
			local Key = (Second * 256 + First) * 4
			buffer.writeu32(High, Key, FirstSextet * 4 + SecondSextet // 16 + (SecondSextet % 16) * 4096)
			buffer.writeu32(Low, Key, (FirstSextet // 4) * 256 + ((FirstSextet % 4) * 64 + SecondSextet) * 65536)
		end
	end

	Cache.HighPairs = High
	Cache.LowPairs = Low
	return High, Low
end

local function PairTables(): (buffer, buffer)
	local High, Low = Cache.HighPairs, Cache.LowPairs
	if High and Low then
		return High, Low
	end
	return BuildPairTables()
end

@native
local function DecodeQuartet(
	Input: buffer,
	At: number,
	Output: buffer,
	OutputAt: number,
	High: buffer,
	Low: buffer
): number
	local Bytes = bit32.bor(
		buffer.readu32(High, bit32.lshift(buffer.readu16(Input, At), 2)),
		buffer.readu32(Low, bit32.lshift(buffer.readu16(Input, At + 2), 2))
	)
	buffer.writeu32(Output, OutputAt, Bytes)
	return Bytes
end

@native
local function DecodeBody(
	Input: buffer,
	Start: number,
	BodyEnd: number,
	Output: buffer,
	OutputStart: number,
	High: buffer,
	Low: buffer
): boolean
	local At = Start
	local OutputAt = OutputStart
	local Invalid = 0
	while At <= BodyEnd - 128 do
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 0, Output, OutputAt + 0, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 4, Output, OutputAt + 3, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 8, Output, OutputAt + 6, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 12, Output, OutputAt + 9, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 16, Output, OutputAt + 12, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 20, Output, OutputAt + 15, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 24, Output, OutputAt + 18, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 28, Output, OutputAt + 21, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 32, Output, OutputAt + 24, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 36, Output, OutputAt + 27, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 40, Output, OutputAt + 30, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 44, Output, OutputAt + 33, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 48, Output, OutputAt + 36, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 52, Output, OutputAt + 39, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 56, Output, OutputAt + 42, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 60, Output, OutputAt + 45, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 64, Output, OutputAt + 48, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 68, Output, OutputAt + 51, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 72, Output, OutputAt + 54, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 76, Output, OutputAt + 57, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 80, Output, OutputAt + 60, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 84, Output, OutputAt + 63, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 88, Output, OutputAt + 66, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 92, Output, OutputAt + 69, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 96, Output, OutputAt + 72, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 100, Output, OutputAt + 75, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 104, Output, OutputAt + 78, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 108, Output, OutputAt + 81, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 112, Output, OutputAt + 84, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 116, Output, OutputAt + 87, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 120, Output, OutputAt + 90, High, Low)))
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At + 124, Output, OutputAt + 93, High, Low)))
		At += 128
		OutputAt += 96
	end
	while At < BodyEnd do
		Invalid = bit32.bor(Invalid, (DecodeQuartet(Input, At, Output, OutputAt, High, Low)))
		At += 4
		OutputAt += 3
	end
	return not bit32.btest(Invalid, INVALID_ENTRY)
end

function Base64.Decode(Input: buffer, Start: number, Length: number, Output: buffer, OutputStart: number): number?
	if Length == 0 then
		return 0
	end
	if Length % 4 ~= 0 then
		return nil
	end

	local LastAt = Start + Length - 4
	local Padding = 0
	if buffer.readu8(Input, LastAt + 3) == PADDING then
		Padding = if buffer.readu8(Input, LastAt + 2) == PADDING then 2 else 1
	end

	if LastAt > Start then
		local High, Low = PairTables()
		local IsCalled, IsValid = pcall(DecodeBody, Input, Start, LastAt, Output, OutputStart, High, Low)
		if not IsCalled or not IsValid then
			return nil
		end
	end

	local First = buffer.readu8(SEXTET_OF, buffer.readu8(Input, LastAt))
	local Second = buffer.readu8(SEXTET_OF, buffer.readu8(Input, LastAt + 1))
	local Third = if Padding < 2 then buffer.readu8(SEXTET_OF, buffer.readu8(Input, LastAt + 2)) else 0
	local Fourth = if Padding < 1 then buffer.readu8(SEXTET_OF, buffer.readu8(Input, LastAt + 3)) else 0
	local Unused = if Padding == 2 then bit32.band(Second, 15) elseif Padding == 1 then bit32.band(Third, 3) else 0
	if bit32.bor(First, Second, Third, Fourth) >= 64 or Unused ~= 0 then
		return nil
	end

	local OutputAt = OutputStart + (LastAt - Start) // 4 * 3
	buffer.writeu8(Output, OutputAt, bit32.bor(bit32.lshift(First, 2), bit32.rshift(Second, 4)))
	if Padding < 2 then
		buffer.writeu8(Output, OutputAt + 1, bit32.bor(bit32.lshift(Second, 4), bit32.rshift(Third, 2)))
	end
	if Padding < 1 then
		buffer.writeu8(Output, OutputAt + 2, bit32.bor(bit32.lshift(Third, 6), Fourth))
	end
	return (LastAt - Start) // 4 * 3 + 3 - Padding
end

function Base64.ClearCaches()
	Cache.HighPairs = nil
	Cache.LowPairs = nil
end

return Base64
