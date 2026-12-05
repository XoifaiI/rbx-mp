--!strict
--!optimize 2

--[=[
	LZ4: decodes an LZ4 frame held in part of one buffer into part of another. A block may copy from earlier
	blocks of its frame, so a frame is always decoded into one place. Short copies write a whole 8, 16 or 32 bytes,
	so anything in the room given past the bytes decoded may be overwritten. Block and content checksums are
	skipped, not verified; dictionaries are not supported

	Return type: the LZ4 module table
	Example usage:
		local Written, Problem = LZ4.DecodeFrame(Input, Start, Length, Output, OutputStart, OutputLength)
--]=]

local FRAME_MAGIC = 0x184D2204
local VERSION = 1
local MIN_MATCH = 4
local DESCRIPTOR_START = 4
local SMALLEST_FRAME = 7
local UNCOMPRESSED_BLOCK = 0x80000000

local LZ4 = {}

@native
local function CopyBytes(Target: buffer, TargetAt: number, Source: buffer, SourceAt: number, Length: number)
	if Length >= 64 then
		buffer.copy(Target, TargetAt, Source, SourceAt, Length)
		return
	end

	local Offset = 0
	while Offset <= Length - 8 do
		buffer.writef64(Target, TargetAt + Offset, buffer.readf64(Source, SourceAt + Offset))
		Offset += 8
	end
	if Offset <= Length - 4 then
		buffer.writeu32(Target, TargetAt + Offset, buffer.readu32(Source, SourceAt + Offset))
		Offset += 4
	end
	while Offset < Length do
		buffer.writeu8(Target, TargetAt + Offset, buffer.readu8(Source, SourceAt + Offset))
		Offset += 1
	end
end

@native
local function DecodeBlock(
	Input: buffer,
	BlockStart: number,
	BlockEnd: number,
	Output: buffer,
	WindowStart: number,
	Written: number,
	OutputEnd: number
): number?
	local At = BlockStart
	local Out = Written
	while At < BlockEnd do
		local Token = buffer.readu8(Input, At)
		At += 1

		local Literals = bit32.rshift(Token, 4)
		if Literals == 15 then
			repeat
				if At >= BlockEnd then
					return nil
				end
				local Extra = buffer.readu8(Input, At)
				At += 1
				Literals += Extra
			until Extra ~= 255
		end
		if Literals <= 8 and At + 8 <= BlockEnd and Out + 8 <= OutputEnd then
			buffer.writef64(Output, Out, buffer.readf64(Input, At))
		elseif At + Literals > BlockEnd or Out + Literals > OutputEnd then
			return nil
		elseif Literals > 0 then
			CopyBytes(Output, Out, Input, At, Literals)
		end
		At += Literals
		Out += Literals
		if At + 2 > BlockEnd then
			return if At == BlockEnd then Out else nil
		end
		local Distance = buffer.readu16(Input, At)
		At += 2
		if Distance == 0 or Distance > Out - WindowStart then
			return nil
		end

		local Length = bit32.band(Token, 15) + MIN_MATCH
		if Length == 15 + MIN_MATCH then
			repeat
				if At >= BlockEnd then
					return nil
				end
				local Extra = buffer.readu8(Input, At)
				At += 1
				Length += Extra
			until Extra ~= 255
		end
		local From = Out - Distance
		if Distance >= 8 and Length <= 16 and Out + 16 <= OutputEnd then
			buffer.writef64(Output, Out, buffer.readf64(Output, From))
			buffer.writef64(Output, Out + 8, buffer.readf64(Output, From + 8))
			Out += Length
		elseif Distance >= 8 and Length <= 32 and Out + 32 <= OutputEnd then
			buffer.writef64(Output, Out, buffer.readf64(Output, From))
			buffer.writef64(Output, Out + 8, buffer.readf64(Output, From + 8))
			buffer.writef64(Output, Out + 16, buffer.readf64(Output, From + 16))
			buffer.writef64(Output, Out + 24, buffer.readf64(Output, From + 24))
			Out += Length
		elseif Out + Length > OutputEnd then
			return nil
		elseif Distance >= Length then
			CopyBytes(Output, Out, Output, From, Length)
			Out += Length
		elseif Distance == 1 then
			buffer.fill(Output, Out, buffer.readu8(Output, From), Length)
			Out += Length
		else
			local Remaining = Length
			local Stride = Distance
			while Stride < 8 and Remaining >= Stride do
				for Offset = 0, Stride - 1 do
					buffer.writeu8(Output, Out + Offset, buffer.readu8(Output, From + Offset))
				end
				Out += Stride
				Remaining -= Stride
				Stride *= 2
			end
			while Remaining >= 8 do
				buffer.writef64(Output, Out, buffer.readf64(Output, From))
				Out += 8
				From += 8
				Remaining -= 8
			end
			for Offset = 0, Remaining - 1 do
				buffer.writeu8(Output, Out + Offset, buffer.readu8(Output, From + Offset))
			end
			Out += Remaining
		end
	end
	return nil
end

function LZ4.DecodeFrame(
	Input: buffer,
	Start: number,
	Length: number,
	Output: buffer,
	OutputStart: number,
	OutputLength: number
): (number?, string?)
	local InputEnd = Start + Length
	local OutputEnd = OutputStart + OutputLength
	if Length < SMALLEST_FRAME or buffer.readu32(Input, Start) ~= FRAME_MAGIC then
		return nil, "the data is not an LZ4 frame"
	end

	local Flags = buffer.readu8(Input, Start + DESCRIPTOR_START)
	local Descriptor = buffer.readu8(Input, Start + DESCRIPTOR_START + 1)
	if bit32.rshift(Flags, 6) ~= VERSION or bit32.btest(Flags, 0x02) or bit32.btest(Descriptor, 0x8F) then
		return nil,
			`the LZ4 frame descriptor {string.format("%02X %02X", Flags, Descriptor)} is not a version this reader knows`
	end
	if bit32.btest(Flags, 0x01) then
		return nil, "the LZ4 frame needs a dictionary, which this reader does not support"
	end

	local HasBlockChecksums = bit32.btest(Flags, 0x10)
	local HasContentSize = bit32.btest(Flags, 0x08)
	local HasContentChecksum = bit32.btest(Flags, 0x04)
	local LargestBlock = bit32.lshift(1, 2 * bit32.extract(Descriptor, 4, 3) + 8)
	local ContentSize: number? = nil
	local At = Start + DESCRIPTOR_START + 2
	if HasContentSize then
		if At + 8 > InputEnd then
			return nil, "the LZ4 frame ends inside its descriptor"
		end
		ContentSize = buffer.readu32(Input, At) + buffer.readu32(Input, At + 4) * 2 ^ 32
		At += 8
	end
	At += 1

	local Out = OutputStart
	while true do
		if At + 4 > InputEnd then
			return nil, "the LZ4 frame ends before its end mark"
		end
		local Word = buffer.readu32(Input, At)
		At += 4
		if Word == 0 then
			break
		end

		local BlockSize = bit32.band(Word, bit32.bnot(UNCOMPRESSED_BLOCK))
		local BlockEnd = At + BlockSize
		if BlockSize > LargestBlock or BlockEnd > InputEnd then
			return nil, `an LZ4 block of {BlockSize} bytes does not fit its frame`
		end

		if bit32.btest(Word, UNCOMPRESSED_BLOCK) then
			if Out + BlockSize > OutputEnd then
				return nil, "the LZ4 frame decodes to more than the room given for it"
			end
			CopyBytes(Output, Out, Input, At, BlockSize)
			Out += BlockSize
		else
			local Next = DecodeBlock(Input, At, BlockEnd, Output, OutputStart, Out, OutputEnd)
			if not Next then
				return nil, `the LZ4 block at byte {At - Start} of its frame is damaged or decodes past the room given`
			end
			Out = Next
		end
		At = BlockEnd + if HasBlockChecksums then 4 else 0
	end

	if HasContentChecksum then
		At += 4
	end
	if At > InputEnd then
		return nil, "the LZ4 frame ends inside its checksum"
	end

	local Written = Out - OutputStart
	if ContentSize and ContentSize ~= Written then
		return nil, `the LZ4 frame says it holds {ContentSize} bytes but decodes to {Written}`
	end
	return Written, nil
end

return LZ4
