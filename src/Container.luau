--!strict
--!optimize 2

--[=[
	Container: finds the blocks of a GPRX container, the MicroProfiler's capture format, and turns a locator,
	or some bytes past one, into a position in a block's raw payload. Headers are binary, or hex text in a
	.x.html dump; payloads are raw, Base64, an LZ4 frame, or Base64 of one. A binary container of raw blocks is
	read where it is, its index trusted first as LibMP does; any other is decoded once into a new raw
	container. Each block keeps its type and its second metadata word as u32 halves, and track and segment
	markers, types 2070 to 2081, their first as well; Encoding and StoredSize hold only the blocks that are not
	raw. The Base64 and LZ4 decoders are required by the first block that needs them, so a raw capture never
	loads them

	Text offsets count characters as if the dump began with "<!--", even when only the comment's body is given

	Return type: the Container module table
	Example usage:
		local Blocks, Problem = Container.Read(Data)
		local At = Container.Locate(Blocks, Low, High, 8)
--]=]

type Base64 = typeof(require("./Base64"))
type LZ4 = typeof(require("./LZ4"))

export type Container = {
	Data: buffer,
	Order: { number },
	PayloadStart: { [number]: number },
	VirtualStart: { [number]: number },
	Size: { [number]: number },
	StoredSize: { [number]: number },
	Encoding: { [number]: number },
	BlockType: { [number]: number },
	TypeMeta: { [number]: number },
	Metadata0Low: { [number]: number },
	Metadata0High: { [number]: number },
	Metadata1Low: { [number]: number },
	Metadata1High: { [number]: number },
}

type Form = {
	HeaderSize: number,
	TrailerSize: number,
	MissingStart: number,
	IsText: boolean,
}

local HEADER_SIZE = 32
local TRAILER_SIZE = 24
local TRAILER_STEP = 512
local INDEX_ENTRY_SIZE = 40
local DEFERRED_SIZE = 0xFFFFFFFF
local LARGEST_PAYLOAD = 2 ^ 31
local TRAILER_GUID = "\x71\x8C\x50\x7D\x3A\xBD\x43\x6A\xA3\x1C\xB7\xA5\x2B\xB5\xE4\x24"
local TRAILER_GUID_TEXT = "718C507D3ABD436AA31CB7A52BB5E424"

local MAGIC_FORMAT = 0x46423041
local MAGIC_COMMENT = 0x2D2D213C
local CONTAINER_VERSION = 1
local DATA_FORMAT_MAJOR = 1
local SIGNATURE_LOW = 0x01030308
local SIGNATURE_HIGH = 0xC5A83F

local RAW = 0
local BASE64 = 1
local LZ4_AND_BASE64 = 3
local PADDING = 61

local TYPE_TERMINATOR = 1031
local TYPE_GLOBAL_INDEX = 1033
local TYPE_DATA = 1050
local TYPE_TRACK_START = 2070
local TYPE_SEGMENT_FINISH = 2081

local BINARY: Form = { HeaderSize = HEADER_SIZE, TrailerSize = TRAILER_SIZE, MissingStart = 0, IsText = false }
local TEXT: Form = { HeaderSize = 64, TrailerSize = 48, MissingStart = 0, IsText = true }
local TEXT_BODY: Form = { HeaderSize = 64, TrailerSize = 48, MissingStart = 4, IsText = true }

local INVALID_DIGIT = 255
local DIGIT_VALUE: buffer = buffer.create(256)
buffer.fill(DIGIT_VALUE, 0, INVALID_DIGIT)
for Value = 0, 15 do
	buffer.writeu8(DIGIT_VALUE, string.byte(string.format("%X", Value)), Value)
	buffer.writeu8(DIGIT_VALUE, string.byte(string.format("%x", Value)), Value)
end

local Container = {}

local function AlignUp(Value: number, Alignment: number): number
	return Value + -Value % Alignment
end

local function New(Data: buffer): Container
	return {
		Data = Data,
		Order = {},
		PayloadStart = {},
		VirtualStart = {},
		Size = {},
		StoredSize = {},
		Encoding = {},
		BlockType = {},
		TypeMeta = {},
		Metadata0Low = {},
		Metadata0High = {},
		Metadata1Low = {},
		Metadata1High = {},
	}
end

local function FormOf(Data: buffer): Form?
	local First = buffer.readu32(Data, 0)
	if First == MAGIC_FORMAT then
		return TEXT_BODY
	end
	if buffer.readu32(Data, 4) ~= MAGIC_FORMAT then
		return nil
	end
	return if First == MAGIC_COMMENT then TEXT else BINARY
end

local function HexToBytes(Data: buffer, At: number, Count: number, Target: buffer, TargetAt: number): boolean
	for Index = 0, Count - 1 do
		local High = buffer.readu8(DIGIT_VALUE, buffer.readu8(Data, At + Index * 2))
		local Low = buffer.readu8(DIGIT_VALUE, buffer.readu8(Data, At + Index * 2 + 1))
		if High == INVALID_DIGIT or Low == INVALID_DIGIT then
			return false
		end
		buffer.writeu8(Target, TargetAt + Index, High * 16 + Low)
	end
	return true
end

local function HeaderAt(Data: buffer, Form: Form, At: number, Scratch: buffer): (buffer?, number)
	if not Form.IsText then
		return Data, At
	end

	local Physical = At - Form.MissingStart
	buffer.fill(Scratch, 0, 0, HEADER_SIZE)
	if At == 0 then
		return if HexToBytes(Data, Physical + 16, HEADER_SIZE - 8, Scratch, 8) then Scratch else nil, 0
	end
	return if HexToBytes(Data, Physical, HEADER_SIZE, Scratch, 0) then Scratch else nil, 0
end

local function TrailerAt(Data: buffer, Form: Form, End: number, Scratch: buffer): (number?, number?)
	local Physical = End - Form.MissingStart
	if not Form.IsText then
		if buffer.readstring(Data, Physical - 16, 16) ~= TRAILER_GUID then
			return nil, nil
		end
		return buffer.readu32(Data, Physical - 24), buffer.readu32(Data, Physical - 20)
	end

	if buffer.readstring(Data, Physical - 32, 32) ~= TRAILER_GUID_TEXT then
		return nil, nil
	end
	if not HexToBytes(Data, Physical - 48, 8, Scratch, 0) then
		return nil, nil
	end
	return buffer.readu32(Scratch, 0), buffer.readu32(Scratch, 4)
end

local function Register(
	self: Container,
	Header: buffer,
	HeaderStart: number,
	PayloadStart: number,
	StoredSize: number
): string?
	local BlockType = buffer.readu16(Header, HeaderStart + 16)
	local Id = buffer.readu32(Header, HeaderStart + 20)
	local Low = buffer.readu32(Header, HeaderStart + 8)
	local High = buffer.readu32(Header, HeaderStart + 12)

	if #self.Order == 0 then
		if BlockType ~= CONTAINER_VERSION then
			return `container version {BlockType} is not supported; this reader knows version {CONTAINER_VERSION}`
		end
		local Major = bit32.rshift(High, 24)
		if Low ~= SIGNATURE_LOW or bit32.band(High, 0xFFFFFF) ~= SIGNATURE_HIGH or Major ~= DATA_FORMAT_MAJOR then
			return `data format {Major} with signature {string.format("%06X%08X", bit32.band(High, 0xFFFFFF), Low)} is not MicroProfiler data this reader knows`
		end
	end

	table.insert(self.Order, Id)
	self.PayloadStart[Id] = PayloadStart
	self.VirtualStart[Id] = if BlockType == TYPE_DATA then Low else 0
	self.Size[Id] = buffer.readu32(Header, HeaderStart + 24)
	local Encoding = buffer.readu8(Header, HeaderStart + 19)
	if Encoding ~= RAW then
		self.Encoding[Id] = Encoding
		self.StoredSize[Id] = StoredSize
	end
	self.BlockType[Id] = BlockType
	self.TypeMeta[Id] = buffer.readu8(Header, HeaderStart + 18)
	if BlockType >= TYPE_TRACK_START and BlockType <= TYPE_SEGMENT_FINISH then
		self.Metadata0Low[Id] = buffer.readu32(Header, HeaderStart)
		self.Metadata0High[Id] = buffer.readu32(Header, HeaderStart + 4)
	end
	self.Metadata1Low[Id] = Low
	self.Metadata1High[Id] = High
	return nil
end

local function ScanIndex(self: Container): boolean
	local Data = self.Data
	local Total = buffer.len(Data)
	if Total < HEADER_SIZE + TRAILER_SIZE or buffer.readstring(Data, Total - 16, 16) ~= TRAILER_GUID then
		return false
	end

	local Entries = buffer.readu32(Data, Total - 24)
	local Distance = buffer.readu32(Data, Total - 20)
	if Distance > Total or Total - Distance < HEADER_SIZE or Distance < TRAILER_SIZE then
		return false
	end

	local IndexStart = Total - Distance
	local IndexHeader = IndexStart - HEADER_SIZE
	local IndexSize = buffer.readu32(Data, IndexHeader + 28)
	local IndexUncompressed = buffer.readu32(Data, IndexHeader + 24)
	local IsDeferred = IndexSize == DEFERRED_SIZE
	if
		buffer.readu16(Data, IndexHeader + 16) ~= TYPE_GLOBAL_INDEX
		or buffer.readu8(Data, IndexHeader + 19) ~= RAW
		or (not IsDeferred and IndexSize ~= Distance)
		or Entries > Distance - TRAILER_SIZE
		or IndexUncompressed ~= (if IsDeferred then Entries else Distance)
		or Entries < INDEX_ENTRY_SIZE
		or Entries % INDEX_ENTRY_SIZE ~= 0
	then
		return false
	end

	local NextPacked = HEADER_SIZE
	local NextTrailed = HEADER_SIZE
	for Entry = IndexStart, IndexStart + Entries - INDEX_ENTRY_SIZE, INDEX_ENTRY_SIZE do
		local Encoding = buffer.readu8(Data, Entry + 19)
		local Uncompressed = buffer.readu32(Data, Entry + 24)
		local Size = buffer.readu32(Data, Entry + 28)
		local Offset = buffer.readu32(Data, Entry + 32) + buffer.readu32(Data, Entry + 36) * 2 ^ 32
		if
			Encoding > LZ4_AND_BASE64
			or (Encoding == RAW and Size ~= Uncompressed)
			or Uncompressed > LARGEST_PAYLOAD
			or (Offset ~= NextPacked and Offset ~= NextTrailed)
			or Offset > IndexHeader
			or Offset + Size > IndexHeader
		then
			return false
		end

		NextPacked = AlignUp(Offset + Size, 8) + HEADER_SIZE
		NextTrailed = Offset + AlignUp(Size + TRAILER_SIZE, TRAILER_STEP) + HEADER_SIZE
		if Register(self, Data, Entry, Offset, Size) then
			return false
		end
	end

	if IndexStart ~= NextPacked and IndexStart ~= NextTrailed then
		return false
	end
	return Register(self, Data, IndexHeader, IndexStart, Entries) == nil
end

local function FindTrailer(
	Data: buffer,
	Form: Form,
	PayloadStart: number,
	Encoding: number,
	Uncompressed: number,
	Scratch: buffer
): (number?, number?)
	local Total = buffer.len(Data) + Form.MissingStart
	for End = PayloadStart + TRAILER_STEP, Total, TRAILER_STEP do
		local Actual, Distance = TrailerAt(Data, Form, End, Scratch)
		if
			Actual
			and Distance
			and Distance == End - PayloadStart
			and Actual <= Distance - Form.TrailerSize
			and (Encoding ~= RAW or Actual == Uncompressed)
		then
			return Actual, Distance
		end
	end
	return nil, nil
end

local function ScanBlocks(self: Container, Form: Form, Scratch: buffer): string?
	local Data = self.Data
	local Total = buffer.len(Data) + Form.MissingStart
	local At = 0
	while At + Form.HeaderSize <= Total do
		local Header, HeaderStart = HeaderAt(Data, Form, At, Scratch)
		if not Header then
			break
		end

		local BlockType = buffer.readu16(Header, HeaderStart + 16)
		local Encoding = buffer.readu8(Header, HeaderStart + 19)
		local Uncompressed = buffer.readu32(Header, HeaderStart + 24)
		local Size = buffer.readu32(Header, HeaderStart + 28)
		if Encoding > LZ4_AND_BASE64 or (Encoding == RAW and Size ~= DEFERRED_SIZE and Size ~= Uncompressed) then
			break
		end

		local PayloadStart = At + Form.HeaderSize
		local Stored, Distance = Size, Size
		if Size == DEFERRED_SIZE then
			local Found, FoundDistance = FindTrailer(Data, Form, PayloadStart, Encoding, Uncompressed, Scratch)
			if not Found or not FoundDistance then
				break
			end
			Stored, Distance = Found, FoundDistance
		end
		if Uncompressed > LARGEST_PAYLOAD or Distance > Total - PayloadStart then
			break
		end

		local Problem = Register(self, Header, HeaderStart, PayloadStart - Form.MissingStart, Stored)
		if Problem then
			return Problem
		end

		At = AlignUp(PayloadStart + Distance, 8)
		if BlockType == TYPE_GLOBAL_INDEX or BlockType == TYPE_TERMINATOR then
			break
		end
	end
	return nil
end

local function Base64Length(Data: buffer, At: number, Stored: number): number
	if Stored == 0 then
		return 0
	end
	if Stored % 4 ~= 0 then
		return -1
	end
	local Padding = 0
	if buffer.readu8(Data, At + Stored - 1) == PADDING then
		Padding = if buffer.readu8(Data, At + Stored - 2) == PADDING then 2 else 1
	end
	return Stored // 4 * 3 - Padding
end

local Decoders: { Base64: Base64?, LZ4: LZ4? } = { Base64 = nil, LZ4 = nil }

local function LoadBase64(): Base64
	local Loaded = Decoders.Base64 or require("./Base64")
	Decoders.Base64 = Loaded
	return Loaded
end

local function LoadLZ4(): LZ4
	local Loaded = Decoders.LZ4 or require("./LZ4")
	Decoders.LZ4 = Loaded
	return Loaded
end

local function DecodePayload(self: Container, Id: number, Output: buffer, OutputAt: number, Frame: buffer): string?
	local Data = self.Data
	local At = self.PayloadStart[Id]
	local Stored = self.StoredSize[Id] or self.Size[Id]
	local Size = self.Size[Id]
	local Encoding = self.Encoding[Id] or RAW
	if At + Stored > buffer.len(Data) then
		return `block {Id} runs past the end of the data`
	end

	if Encoding == RAW then
		buffer.copy(Output, OutputAt, Data, At, Size)
		return nil
	end

	if Encoding == BASE64 then
		if
			Base64Length(Data, At, Stored) ~= Size
			or LoadBase64().Decode(Data, At, Stored, Output, OutputAt) ~= Size
		then
			return `block {Id} is not Base64 of {Size} bytes`
		end
		return nil
	end

	local Source = Data
	local SourceAt = At
	local FrameLength = Stored
	if Encoding == LZ4_AND_BASE64 then
		FrameLength = Base64Length(Data, At, Stored)
		if FrameLength < 0 or LoadBase64().Decode(Data, At, Stored, Frame, 0) ~= FrameLength then
			return `block {Id} is not Base64`
		end
		Source = Frame
		SourceAt = 0
	end

	local Written, Problem = LoadLZ4().DecodeFrame(Source, SourceAt, FrameLength, Output, OutputAt, Size)
	if Written ~= Size then
		return `block {Id}: {Problem or `its LZ4 frame holds {Written} bytes, not {Size}`}`
	end
	return nil
end

local function Unpack(self: Container): (Container?, string?)
	local Total = 0
	local LargestFrame = 0
	for _, Id in self.Order do
		if self.BlockType[Id] == TYPE_GLOBAL_INDEX then
			continue
		end
		Total += HEADER_SIZE + AlignUp(self.Size[Id], 8)
		if self.Encoding[Id] == LZ4_AND_BASE64 then
			LargestFrame = math.max(LargestFrame, self.StoredSize[Id] // 4 * 3)
		end
	end

	local Data = buffer.create(Total)
	local Frame = buffer.create(LargestFrame)
	local Unpacked = New(Data)
	local At = 0
	for _, Id in self.Order do
		if self.BlockType[Id] == TYPE_GLOBAL_INDEX then
			continue
		end

		local Size = self.Size[Id]
		if At == 0 then
			buffer.writeu32(Data, 4, MAGIC_FORMAT)
		else
			buffer.writeu32(Data, At, self.Metadata0Low[Id] or 0)
			buffer.writeu32(Data, At + 4, self.Metadata0High[Id] or 0)
		end
		buffer.writeu32(Data, At + 8, self.Metadata1Low[Id])
		buffer.writeu32(Data, At + 12, self.Metadata1High[Id])
		buffer.writeu16(Data, At + 16, self.BlockType[Id])
		buffer.writeu8(Data, At + 18, self.TypeMeta[Id])
		buffer.writeu32(Data, At + 20, Id)
		buffer.writeu32(Data, At + 24, Size)
		buffer.writeu32(Data, At + 28, Size)

		local Problem = DecodePayload(self, Id, Data, At + HEADER_SIZE, Frame)
		if Problem then
			return nil, Problem
		end
		Register(Unpacked, Data, At, At + HEADER_SIZE, Size)
		At += HEADER_SIZE + AlignUp(Size, 8)
	end
	return Unpacked, nil
end

local function IsAllRaw(self: Container): boolean
	return next(self.Encoding) == nil
end

function Container.Read(Data: buffer): (Container?, string?)
	if buffer.len(Data) < HEADER_SIZE then
		return nil, `{buffer.len(Data)} bytes is too short to be a MicroProfiler capture`
	end

	local Form = FormOf(Data)
	if not Form then
		return nil, "the data does not start with the MicroProfiler capture header"
	end

	local Indexed = New(Data)
	if Form == BINARY and ScanIndex(Indexed) then
		if IsAllRaw(Indexed) then
			return Indexed, nil
		end
		return Unpack(Indexed)
	end

	local Walked = New(Data)
	local Problem = ScanBlocks(Walked, Form, buffer.create(HEADER_SIZE))
	if Problem then
		return nil, Problem
	end
	if Form == BINARY and IsAllRaw(Walked) then
		return Walked, nil
	end
	return Unpack(Walked)
end

local function LocateAfter(self: Container, Low: number, High: number, Skip: number, Size: number): number?
	local Start = self.PayloadStart[High]
	if not Start then
		return nil
	end

	local Offset = Low * 8 + Skip - self.VirtualStart[High]
	if Offset < 0 or Offset + Size > self.Size[High] then
		return nil
	end
	return Start + Offset
end

Container.LocateAfter = LocateAfter

function Container.Locate(self: Container, Low: number, High: number, Size: number): number?
	return (LocateAfter(self, Low, High, 0, Size))
end

return Container
