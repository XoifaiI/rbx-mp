--!strict
--!optimize 2

--[=[
	Descriptors: decodes LibMP's descriptor tables, the FlatBuffers a capture keeps for each frame, timer,
	thread, group and counter, into plain tables. A frame's ticks come twice: as u64, which loses precision
	above 2^53 as the GPU's nanosecond ticks do, and as the exact low 48 bits a thread log stores. A frame's
	thread logs stay where they are, as the position and count of their 24-byte records

	Return type: the Descriptors module table
	Example usage:
		local Timer = Descriptors.Timer(Data, At)
--]=]

local FlatBuffers = require("./FlatBuffers")

export type Frame = {
	Id: number,
	AbsoluteId: number,
	TickStartCpu: number,
	TickEndCpu: number,
	TickStartGpu: number,
	TickEndGpu: number,
	LogTickStartCpu: number,
	LogTickEndCpu: number,
	LogTickStartGpu: number,
	LogTickEndGpu: number,
	LabelOffsetMin: number,
	LabelOffsetMax: number,
	IsPaused: boolean,
	IsIncomplete: boolean,
	LogsAt: number,
	LogCount: number,
}

export type Timer = {
	Id: number,
	Name: string,
	GroupId: number,
	Color: number,
	IsUserTimer: boolean,
}

export type Thread = {
	Id: number,
	Name: string,
	BufferSize: number,
	IsGpu: boolean,
}

export type Group = {
	Id: number,
	Name: string,
	Color: number,
	IsGpu: boolean,
}

export type Counter = {
	Id: number,
	Name: string,
	Parent: number,
	Sibling: number,
	FirstChild: number,
	Level: number,
}

local Descriptors = {}

function Descriptors.Frame(Data: buffer, At: number): Frame
	local LogsAt, LogCount = FlatBuffers.Vector(Data, At, 24)
	return {
		Id = FlatBuffers.U32(Data, At, 4),
		AbsoluteId = FlatBuffers.U32(Data, At, 6),
		TickStartCpu = FlatBuffers.U64(Data, At, 8),
		TickEndCpu = FlatBuffers.U64(Data, At, 10),
		TickStartGpu = FlatBuffers.U64(Data, At, 12),
		TickEndGpu = FlatBuffers.U64(Data, At, 14),
		LogTickStartCpu = FlatBuffers.U48(Data, At, 8),
		LogTickEndCpu = FlatBuffers.U48(Data, At, 10),
		LogTickStartGpu = FlatBuffers.U48(Data, At, 12),
		LogTickEndGpu = FlatBuffers.U48(Data, At, 14),
		LabelOffsetMin = FlatBuffers.U64(Data, At, 16),
		LabelOffsetMax = FlatBuffers.U64(Data, At, 18),
		IsPaused = FlatBuffers.Bool(Data, At, 20),
		IsIncomplete = FlatBuffers.Bool(Data, At, 22),
		LogsAt = LogsAt,
		LogCount = LogCount,
	}
end

function Descriptors.Timer(Data: buffer, At: number): Timer
	return {
		Id = FlatBuffers.U32(Data, At, 4),
		Name = FlatBuffers.String(Data, At, 6),
		GroupId = FlatBuffers.U32(Data, At, 8),
		Color = FlatBuffers.U32(Data, At, 10),
		IsUserTimer = FlatBuffers.Bool(Data, At, 12),
	}
end

function Descriptors.Thread(Data: buffer, At: number): Thread
	return {
		Id = FlatBuffers.U32(Data, At, 4),
		Name = FlatBuffers.String(Data, At, 6),
		BufferSize = FlatBuffers.U32(Data, At, 8),
		IsGpu = FlatBuffers.Bool(Data, At, 10),
	}
end

function Descriptors.Group(Data: buffer, At: number): Group
	return {
		Id = FlatBuffers.U32(Data, At, 4),
		Name = FlatBuffers.String(Data, At, 6),
		Color = FlatBuffers.U32(Data, At, 8),
		IsGpu = FlatBuffers.Bool(Data, At, 10),
	}
end

function Descriptors.Counter(Data: buffer, At: number): Counter
	return {
		Id = FlatBuffers.U32(Data, At, 4),
		Name = FlatBuffers.String(Data, At, 6),
		Parent = FlatBuffers.U32(Data, At, 8),
		Sibling = FlatBuffers.U32(Data, At, 10),
		FirstChild = FlatBuffers.U32(Data, At, 12),
		Level = FlatBuffers.U8(Data, At, 14),
	}
end

return Descriptors
