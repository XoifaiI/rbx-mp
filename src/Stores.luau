--!strict
--!optimize 2

--[=[
	Stores: finds values in a capture's KVStore blocks. The stores between two positions in the container's
	block order are grouped by kind once, and a lookup asks every store of a kind in block order, falling back
	to the generic stores when there are none of that kind; GetLatest asks them newest first and stops at the
	first that holds the key. Keys are built from LibMP's query numbers. Frame descriptors are split across
	Frames stores by frame id, so a frame asks only the store that holds it

	Return type: the Stores module table
	Example usage:
		local Found = Stores.Group(Blocks, 1, #Blocks.Order)
		local TimerIds = Stores.GetAll(Found, Stores.Kind.LongTerm, Stores.Key(14))
--]=]

local Container = require("./Container")
local FlatBuffers = require("./FlatBuffers")
local KVStore = require("./KVStore")

type Container = Container.Container

export type Stores = {
	Blocks: Container,
	ByKind: { [number]: { number } },
}

local TYPE_KV_STORE = 1070
local GENERIC = 0
local FRAMES = 3
local LAST_KIND = 6
local FULL_KEY = 0x7F000000
local ID_MASK = 0xFFFFFF
local SIZE_PREFIX = 4

local Stores = {}

Stores.Kind = table.freeze({
	Generic = GENERIC,
	ShortTerm = 1,
	LongTerm = 2,
	Frames = FRAMES,
	Counters = 5,
})

local NONE = table.freeze({} :: { number })

function Stores.Key(Operation: number): number
	return FULL_KEY + Operation
end

function Stores.IdKey(Operation: number, Id: number): number
	return bit32.bor(bit32.lshift(Operation, 24), bit32.band(Id, ID_MASK))
end

function Stores.Group(Blocks: Container, First: number, Last: number): Stores
	local ByKind: { [number]: { number } } = {}
	local Order, BlockType, TypeMeta = Blocks.Order, Blocks.BlockType, Blocks.TypeMeta
	for Position = First, Last do
		local Id = Order[Position]
		if BlockType[Id] ~= TYPE_KV_STORE then
			continue
		end

		local Kind = TypeMeta[Id]
		if Kind > LAST_KIND then
			Kind = GENERIC
		end
		local List = ByKind[Kind]
		if not List then
			List = {}
			ByKind[Kind] = List
		end
		table.insert(List, Id)
	end
	return { Blocks = Blocks, ByKind = ByKind }
end

local function Of(self: Stores, Kind: number): { number }
	return self.ByKind[Kind] or self.ByKind[GENERIC] or NONE
end

local function FirstIn(Blocks: Container, List: { number }, Key: number): (number?, number?)
	for _, Store in List do
		local Low, High = KVStore.Get(Blocks, Store, Key)
		if Low then
			return Low, High
		end
	end
	return nil, nil
end

local function Get(self: Stores, Kind: number, Key: number): (number?, number?)
	local Low, High = FirstIn(self.Blocks, Of(self, Kind), Key)
	return Low, High
end

Stores.Get = Get

function Stores.GetAll(self: Stores, Kind: number, Key: number): { number }
	local Values = {}
	for _, Store in Of(self, Kind) do
		KVStore.GetAll(self.Blocks, Store, Key, Values)
	end
	return Values
end

function Stores.GetLatest(self: Stores, Kind: number, Key: number): { number }
	local Values = {}
	local List = Of(self, Kind)
	for Index = #List, 1, -1 do
		KVStore.GetAll(self.Blocks, List[Index], Key, Values)
		if #Values > 0 then
			break
		end
	end
	return Values
end

local function TableAt(self: Stores, Low: number?, High: number?): number?
	if not Low or not High then
		return nil
	end

	local Blocks = self.Blocks
	local At = Container.Locate(Blocks, Low, High, SIZE_PREFIX)
	if not At or not Container.Locate(Blocks, Low, High, SIZE_PREFIX + buffer.readu32(Blocks.Data, At)) then
		return nil
	end
	return FlatBuffers.Root(Blocks.Data, At + SIZE_PREFIX)
end

Stores.TableAt = TableAt

local function Table(self: Stores, Kind: number, Key: number): number?
	local Low, High = Get(self, Kind, Key)
	return (TableAt(self, Low, High))
end

Stores.Table = Table

function Stores.FrameTable(self: Stores, Key: number, FrameId: number): number?
	local List = self.ByKind[FRAMES]
	if not List then
		return (Table(self, GENERIC, Key))
	end

	local Blocks = self.Blocks
	for Index = 1, #List - 1 do
		if FrameId <= Blocks.Metadata1High[List[Index]] then
			return (TableAt(self, KVStore.Get(Blocks, List[Index], Key)))
		end
	end
	return (TableAt(self, KVStore.Get(Blocks, List[#List], Key)))
end

return Stores
