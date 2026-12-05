--!strict
--!optimize 2

--[=[
	KVStore: reads LibMP's k1v1 hash table, which lives inside one KVStore block. Keys here are one u32 word.
	Every pointer inside a store is a byte offset from the block's payload, and 0 is null. GetAll appends every
	word of every value, so a value of three words adds three entries. Double reads back a double the writer
	stored as two words, which drops its lowest 4 bits. Samples splits such words, three to a sample, into
	frame ids and values, each value a double or two 30-bit halves of a whole number. SampleAtFrame finds the
	value at one frame id by guessing its place from the first and last ids, then scanning toward it

	Return type: the KVStore module table
	Example usage:
		local Low, High = KVStore.Get(Blocks, StoreId, Key)
		KVStore.GetAll(Blocks, StoreId, Key, Ids)
		local Found, Problem = KVStore.Samples(Ids, true)
--]=]

local Container = require("./Container")

type Container = Container.Container

local VALUE_BIT = 0x80000000
local VALUE_LINE_MARK = 0xC0000000
local VALUE_MASK = 0x3FFFFFFF
local LARGEST_VALUE = 8
local SHORTEST_VALUE_LINE = 4

local WORDS_PER_SAMPLE = 3
local SAMPLE_WORD = 2 ^ 30

local DOUBLE_BITS: buffer = buffer.create(8)

export type Samples = {
	FrameIds: { number },
	Values: { number },
}

local KVStore = {}

local function Hash(Key: number): number
	local Mixed = bit32.bxor(2166136261, Key)
	return bit32.bor(bit32.lshift(Mixed, 24) + Mixed * 403, 0)
end

KVStore.Hash = Hash

local function ValueLineLength(self: Container, Store: number): number
	return buffer.readu16(self.Data, self.PayloadStart[Store] + self.Metadata1Low[Store] + 4)
end

@native
local function FindValue(self: Container, Store: number, Key: number): (number?, number)
	local Data = self.Data
	local Start = self.PayloadStart[Store]
	local StoreSize = self.Size[Store]
	local Config = Start + self.Metadata1Low[Store]
	local L1Bits = buffer.readu8(Data, Config)
	local L2Bits = buffer.readu8(Data, Config + 1)
	local LineLength = buffer.readu16(Data, Config + 2)
	local ValueLineWords = buffer.readu16(Data, Config + 4)
	if
		L1Bits >= 32
		or L2Bits >= 32
		or L1Bits + L2Bits > 32
		or LineLength < 3
		or ValueLineWords < SHORTEST_VALUE_LINE
		or 4 * 2 ^ L1Bits > StoreSize
	then
		return nil, 0
	end

	local Hashed = Hash(Key)
	local Line = buffer.readu32(Data, Start + bit32.band(Hashed, 2 ^ L1Bits - 1) * 4)
	if L2Bits > 0 and Line ~= 0 then
		local Slot = bit32.band(bit32.rshift(Hashed, L1Bits), 2 ^ L2Bits - 1)
		Line = buffer.readu32(Data, Start + Line + Slot * 4)
	end

	local Usable = LineLength - 1
	local VisitsLeft = StoreSize // (LineLength * 4)
	while Line ~= 0 and VisitsLeft > 0 do
		VisitsLeft -= 1
		local Words = Start + Line
		local Index = 0
		while Index < Usable and buffer.readu32(Data, Words + Index * 4) ~= 0 do
			local KeyLength = 0
			local IsMatch = true
			while Index < Usable do
				local Word = buffer.readu32(Data, Words + Index * 4)
				if bit32.btest(Word, VALUE_BIT) then
					break
				end
				if KeyLength > 0 or Word ~= Key then
					IsMatch = false
				end
				Index += 1
				KeyLength += 1
			end

			local ValueStart = Index
			while Index < Usable and bit32.btest(buffer.readu32(Data, Words + Index * 4), VALUE_BIT) do
				Index += 1
			end

			if IsMatch and KeyLength == 1 then
				local ValueLength = Index - ValueStart
				if ValueLength == 0 or ValueLength > LARGEST_VALUE then
					return nil, 0
				end
				return Words + ValueStart * 4, ValueLength
			end
		end
		Line = buffer.readu32(Data, Words + Usable * 4)
	end
	return nil, 0
end

function KVStore.Get(self: Container, Store: number, Key: number): (number?, number?)
	local Data = self.Data
	local At, Length = FindValue(self, Store, Key)
	if not At then
		return nil, nil
	end

	local First = buffer.readu32(Data, At)
	if bit32.band(First, VALUE_LINE_MARK) == VALUE_LINE_MARK then
		local Start = self.PayloadStart[Store]
		local Newest = Start + bit32.band(First, VALUE_MASK)
		At = Start + buffer.readu32(Data, Newest + (ValueLineLength(self, Store) - 2) * 4)
	end

	local Word = bit32.band(buffer.readu32(Data, At), VALUE_MASK)
	if Length < 2 then
		return Word, nil
	end
	return Word, bit32.band(buffer.readu32(Data, At + 4), VALUE_MASK)
end

@native
local function AppendWords(Data: buffer, At: number, WordCount: number, Into: { number }, Count: number): number
	for Word = 1, WordCount do
		Into[Count + Word] = bit32.band(buffer.readu32(Data, At + (Word - 1) * 4), VALUE_MASK)
	end
	return Count + WordCount
end

function KVStore.GetAll(self: Container, Store: number, Key: number, Into: { number })
	local Data = self.Data
	local At, Length = FindValue(self, Store, Key)
	if not At then
		return
	end

	local Count = #Into
	local First = buffer.readu32(Data, At)
	if bit32.band(First, VALUE_LINE_MARK) ~= VALUE_LINE_MARK then
		AppendWords(Data, At, Length, Into, Count)
		return
	end

	local Start = self.PayloadStart[Store]
	local LineLength = ValueLineLength(self, Store)
	local Newest = Start + bit32.band(First, VALUE_MASK)
	local Remaining = buffer.readu32(Data, Newest + (LineLength - 3) * 4)
	local PerLine = (LineLength - 1) // Length
	if Length > LineLength - 3 or Remaining < 2 or Remaining > self.Size[Store] // (Length * 4) then
		return
	end

	local Lines: { number } = {}
	local LineCount = 0
	local Line = Newest
	while true do
		LineCount += 1
		Lines[LineCount] = Line
		local Older = buffer.readu32(Data, Line + (LineLength - 1) * 4)
		if Older == 0 or LineCount * PerLine > Remaining + PerLine then
			break
		end
		Line = Start + Older
	end

	for Index = LineCount, 1, -1 do
		local Values = Lines[Index]
		if Remaining == 0 then
			break
		end
		if buffer.readu32(Data, Values) == 0 then
			continue
		end
		Count = AppendWords(Data, Values, math.min(PerLine, Remaining) * Length, Into, Count)
		Remaining -= math.min(PerLine, Remaining)
	end
end

local function Double(Low: number, High: number): number
	buffer.writeu32(DOUBLE_BITS, 0, bit32.lshift(Low, 4))
	buffer.writeu32(DOUBLE_BITS, 4, bit32.bor(bit32.lshift(High, 2), bit32.rshift(Low, 28)))
	return buffer.readf64(DOUBLE_BITS, 0)
end

KVStore.Double = Double

@native
local function DecodeSamples(
	Words: { number },
	IsDouble: boolean,
	Count: number,
	FrameIds: { number },
	Values: { number }
)
	for Index = 1, Count do
		local At = Index * WORDS_PER_SAMPLE - 2
		FrameIds[Index] = Words[At]
		local Low: number, High: number = Words[At + 1], Words[At + 2]
		Values[Index] = if IsDouble then Double(Low, High) else Low + High * SAMPLE_WORD
	end
end

function KVStore.Samples(Words: { number }, IsDouble: boolean): (Samples?, string?)
	local WordCount = #Words
	if WordCount % WORDS_PER_SAMPLE ~= 0 then
		return nil, `has {WordCount} sample words, which is not a whole number of samples`
	end

	local Count = WordCount // WORDS_PER_SAMPLE
	local FrameIds = table.create(Count) :: { number }
	local Values = table.create(Count) :: { number }
	DecodeSamples(Words, IsDouble, Count, FrameIds, Values)
	return { FrameIds = FrameIds, Values = Values }, nil
end

function KVStore.SampleAtFrame(Found: Samples, FrameId: number): number?
	local FrameIds = Found.FrameIds
	local Count = #FrameIds
	if Count == 0 or FrameId < FrameIds[1] or FrameId > FrameIds[Count] then
		return nil
	end
	local First, Last = FrameIds[1], FrameIds[Count]
	if First == Last then
		return if FrameId == First then Found.Values[1] else nil
	end

	local Guess = (FrameId - First) * (Count - 1) // (Last - First) + 1
	if FrameIds[Guess] == FrameId then
		return Found.Values[Guess]
	end
	local Step = if FrameIds[Guess] < FrameId then 1 else -1
	local Index = Guess + Step
	while Index >= 1 and Index <= Count do
		local Here = FrameIds[Index]
		if Here == FrameId then
			return Found.Values[Index]
		end
		if (Step == 1 and Here > FrameId) or (Step == -1 and Here < FrameId) then
			break
		end
		Index += Step
	end
	return nil
end

return KVStore
