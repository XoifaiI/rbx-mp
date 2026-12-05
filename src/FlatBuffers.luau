--!strict
--!optimize 2

--[=[
	FlatBuffers: reads fields of a FlatBuffers table in place. Fields are named by their vtable byte offset
	(4 for the first field, 6 for the second), as flatc generates them; an absent field reads as its default.
	U64 loses precision above 2^53, and U48 keeps only the low 48 bits, exactly

	Return type: the FlatBuffers module table
	Example usage:
		local Table = FlatBuffers.Root(Data, Start)
		local Name = FlatBuffers.String(Data, Table, 6)
--]=]

local FlatBuffers = {}

function FlatBuffers.Root(Data: buffer, Start: number): number
	return Start + buffer.readu32(Data, Start)
end

local function FieldAt(Data: buffer, Table: number, Field: number): number?
	local VTable = Table - buffer.readi32(Data, Table)
	if Field >= buffer.readu16(Data, VTable) then
		return nil
	end

	local Offset = buffer.readu16(Data, VTable + Field)
	if Offset == 0 then
		return nil
	end
	return Table + Offset
end

FlatBuffers.FieldAt = FieldAt

function FlatBuffers.U32(Data: buffer, Table: number, Field: number): number
	local At = FieldAt(Data, Table, Field)
	return if At then buffer.readu32(Data, At) else 0
end

function FlatBuffers.U64(Data: buffer, Table: number, Field: number): number
	local At = FieldAt(Data, Table, Field)
	return if At then buffer.readu32(Data, At) + buffer.readu32(Data, At + 4) * 2 ^ 32 else 0
end

function FlatBuffers.U48(Data: buffer, Table: number, Field: number): number
	local At = FieldAt(Data, Table, Field)
	return if At then buffer.readu32(Data, At) + bit32.band(buffer.readu32(Data, At + 4), 0xFFFF) * 2 ^ 32 else 0
end

function FlatBuffers.U8(Data: buffer, Table: number, Field: number): number
	local At = FieldAt(Data, Table, Field)
	return if At then buffer.readu8(Data, At) else 0
end

function FlatBuffers.Bool(Data: buffer, Table: number, Field: number): boolean
	local At = FieldAt(Data, Table, Field)
	return if At then buffer.readu8(Data, At) ~= 0 else false
end

function FlatBuffers.String(Data: buffer, Table: number, Field: number): string
	local At = FieldAt(Data, Table, Field)
	if not At then
		return ""
	end

	local Start = At + buffer.readu32(Data, At)
	return buffer.readstring(Data, Start + 4, buffer.readu32(Data, Start))
end

function FlatBuffers.Vector(Data: buffer, Table: number, Field: number): (number, number)
	local At = FieldAt(Data, Table, Field)
	if not At then
		return 0, 0
	end

	local Start = At + buffer.readu32(Data, At)
	return Start + 4, buffer.readu32(Data, Start)
end

return FlatBuffers
