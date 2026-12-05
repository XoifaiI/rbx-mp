--!strict
--!optimize 2

--[=[
	Control: drives the MicroProfiler through MicroProfilerService:ProcessCommand as LibMP's Control does, and
	copies a slot out as a buffer for MicroProfile.Open. Each command returns true, or false and why; a wrong
	argument is an error. The first command checks that the engine speaks version 1 of the control channel and
	of the data format. LibMP's experimental streaming commands are left out

	Return type: the Control module table
	Example usage:
		Control.EnableProfiler(true)
		local Data, Problem = Control.Capture(0, "CompressedHtml")
--]=]

local MicroProfilerService = if game then game:GetService("MicroProfilerService") else nil

export type Format = "Raw" | "Compressed" | "CompressedAscii" | "CompressedHtml"

local FORMAT_CODES: { [string]: number } = { Raw = 0, Compressed = 1, CompressedAscii = 2, CompressedHtml = 3 }
local FORMAT_NAMES = "Raw, Compressed, CompressedAscii or CompressedHtml"

local HEADER_SIZE = 32
local LARGEST_PAYLOAD = 12
local RESPONSE_ROOM = 64
local MAGIC_FORMAT = 0x46423041
local SESSION = 1
local MESSAGE_TYPE = 1025
local MESSAGE_BLOCK = 1
local IS_RESPONSE = 1
local BOOL_SIZE = 1
local LAST_TICKET = 0xFFFFFFFF
local LARGEST_I32 = 0x7FFFFFFF
local LARGEST_U32 = 0xFFFFFFFF

local VERSIONS_SIZE = 20
local DATA_FORMAT_AT = 0
local CONTROL_CHANNEL_AT = 4
local ERROR_CODE_AT = 16
local KNOWN_MAJOR = 1

local ENABLE_PROFILER = 10
local ENABLE_CAPTURE = 20
local SHOW_UI = 30
local SET_FRAME_LIMIT = 40
local CAPTURE_TO_SLOT = 50
local RESET_SLOT = 60
local SET_MEMORY_TARGET = 70

local LIVE_SLOT = 0
local TEMPORARY_SLOT = 5

local NOT_IN_ROBLOX = "the MicroProfiler can only be controlled inside Roblox"

local Request = buffer.create(HEADER_SIZE + LARGEST_PAYLOAD)
local Response = buffer.create(RESPONSE_ROOM)

local State = {
	NextTicket = 1,
	VersionsChecked = false,
}

local Control = {}

local function IsWhole(Value: unknown, Largest: number): boolean
	return type(Value) == "number" and Value == math.floor(Value) and Value >= 0 and Value <= Largest
end

local function IsFormat(Value: unknown): boolean
	return type(Value) == "string" and FORMAT_CODES[Value] ~= nil
end

local function Major(At: number): number
	return bit32.rshift(buffer.readu32(Response, At), 16)
end

local function CheckVersions(Service: MicroProfilerService): string?
	local Received = Service:ProcessCommand(Request, 0, 0, Response, 0, RESPONSE_ROOM)
	if Received ~= VERSIONS_SIZE then
		return `the engine answered the version check with {Received} bytes, not {VERSIONS_SIZE}`
	end
	if buffer.readu32(Response, ERROR_CODE_AT) ~= 0 then
		return `the engine refused the control channel, error {buffer.readu32(Response, ERROR_CODE_AT)}`
	end
	if Major(DATA_FORMAT_AT) ~= KNOWN_MAJOR or Major(CONTROL_CHANNEL_AT) ~= KNOWN_MAJOR then
		return `the engine speaks data format {Major(DATA_FORMAT_AT)} and control channel {Major(CONTROL_CHANNEL_AT)}, not {KNOWN_MAJOR}`
	end
	return nil
end

local function IsReplyTo(Received: number, Command: number, Ticket: number): boolean
	return Received == HEADER_SIZE + BOOL_SIZE
		and buffer.readu32(Response, 4) == MAGIC_FORMAT
		and buffer.readu16(Response, 8) == Command
		and buffer.readu16(Response, 10) == SESSION
		and buffer.readu32(Response, 12) == Ticket
		and buffer.readu8(Response, 18) == IS_RESPONSE
		and buffer.readu32(Response, 24) == BOOL_SIZE
end

local function Send(Command: number, Name: string, PayloadSize: number): (boolean, string?)
	local Service = MicroProfilerService
	if not Service then
		return false, NOT_IN_ROBLOX
	end
	if not State.VersionsChecked then
		local Problem = CheckVersions(Service)
		if Problem then
			return false, Problem
		end
		State.VersionsChecked = true
	end

	local Ticket = State.NextTicket
	State.NextTicket = Ticket % LAST_TICKET + 1
	buffer.writeu32(Request, 0, 0)
	buffer.writeu32(Request, 4, MAGIC_FORMAT)
	buffer.writeu16(Request, 8, Command)
	buffer.writeu16(Request, 10, SESSION)
	buffer.writeu32(Request, 12, Ticket)
	buffer.writeu16(Request, 16, MESSAGE_TYPE)
	buffer.writeu16(Request, 18, 0)
	buffer.writeu32(Request, 20, MESSAGE_BLOCK)
	buffer.writeu32(Request, 24, PayloadSize)
	buffer.writeu32(Request, 28, PayloadSize)

	local Received = Service:ProcessCommand(Request, 0, HEADER_SIZE + PayloadSize, Response, 0, RESPONSE_ROOM)
	if Received == 0 then
		return false, `the engine refused {Name}`
	end
	if not IsReplyTo(Received, Command, Ticket) then
		return false, `the engine's reply to {Name} is not a reply to it`
	end
	if buffer.readu8(Response, HEADER_SIZE) == 0 then
		return false, `the engine could not {Name}`
	end
	return true, nil
end

local function SendBool(Command: number, Name: string, On: boolean): (boolean, string?)
	buffer.writeu8(Request, HEADER_SIZE, if On then 1 else 0)
	return Send(Command, Name, 1)
end

local function SendWhole(Command: number, Name: string, Value: number): (boolean, string?)
	buffer.writeu32(Request, HEADER_SIZE, Value)
	return Send(Command, Name, 4)
end

function Control.EnableProfiler(On: boolean): (boolean, string?)
	if type(On) ~= "boolean" then
		error(`EnableProfiler takes true or false, not {On}`, 2)
	end
	return SendBool(ENABLE_PROFILER, "EnableProfiler", On)
end

function Control.EnableCapture(On: boolean): (boolean, string?)
	if type(On) ~= "boolean" then
		error(`EnableCapture takes true or false, not {On}`, 2)
	end
	return SendBool(ENABLE_CAPTURE, "EnableCapture", On)
end

function Control.ShowUI(On: boolean): (boolean, string?)
	if type(On) ~= "boolean" then
		error(`ShowUI takes true or false, not {On}`, 2)
	end
	return SendBool(SHOW_UI, "ShowUI", On)
end

function Control.SetFrameLimit(Frames: number): (boolean, string?)
	if not IsWhole(Frames, LARGEST_I32) then
		error(`SetFrameLimit takes a whole number of frames up to {LARGEST_I32}, not {Frames}`, 2)
	end
	return SendWhole(SET_FRAME_LIMIT, "SetFrameLimit", Frames)
end

function Control.SetMemoryTarget(Megabytes: number): (boolean, string?)
	if not IsWhole(Megabytes, LARGEST_I32) then
		error(`SetMemoryTarget takes a whole number of megabytes up to {LARGEST_I32}, not {Megabytes}`, 2)
	end
	return SendWhole(SET_MEMORY_TARGET, "SetMemoryTarget", Megabytes)
end

function Control.ResetSlot(Slot: number): (boolean, string?)
	if not IsWhole(Slot, LARGEST_U32) then
		error(`ResetSlot takes a whole number slot, not {Slot}`, 2)
	end
	return SendWhole(RESET_SLOT, "ResetSlot", Slot)
end

function Control.CaptureToSlot(Slot: number, MaxFrames: number, Format: Format): (boolean, string?)
	if not IsWhole(Slot, LARGEST_U32) or not IsWhole(MaxFrames, LARGEST_U32) then
		error(`CaptureToSlot takes a whole number slot and frame count, not {Slot} and {MaxFrames}`, 2)
	end
	if not IsFormat(Format) then
		error(`CaptureToSlot takes a format of {FORMAT_NAMES}, not {Format}`, 2)
	end
	buffer.writeu32(Request, HEADER_SIZE, Slot)
	buffer.writeu32(Request, HEADER_SIZE + 4, MaxFrames)
	buffer.writeu32(Request, HEADER_SIZE + 8, FORMAT_CODES[Format])
	return Send(CAPTURE_TO_SLOT, "CaptureToSlot", 12)
end

function Control.ReadSlot(Slot: number): (buffer?, string?)
	if not IsWhole(Slot, LARGEST_U32) then
		error(`ReadSlot takes a whole number slot, not {Slot}`, 2)
	end
	local Service = MicroProfilerService
	if not Service then
		return nil, NOT_IN_ROBLOX
	end

	local Size = Service:GetDataSize(Slot)
	if Size == 0 then
		return nil, `slot {Slot} is empty; is the MicroProfiler running?`
	end

	local Data = buffer.create(Size)
	if Service:GetDataInRange(Slot, 0, Size, Data, 0) ~= Size then
		return nil, `slot {Slot} changed size while it was being read`
	end
	return Data, nil
end

function Control.Capture(MaxFrames: number?, Format: Format?): (buffer?, string?)
	local Frames = MaxFrames or 0
	local Chosen: Format = Format or "Raw"
	if not IsWhole(Frames, LARGEST_U32) then
		error(`Capture takes a whole number of frames, not {Frames}`, 2)
	end
	if not IsFormat(Chosen) then
		error(`Capture takes a format of {FORMAT_NAMES}, not {Chosen}`, 2)
	end
	if Frames == 0 and Chosen == "Raw" then
		return Control.ReadSlot(LIVE_SLOT)
	end

	local Captured, Problem = Control.CaptureToSlot(TEMPORARY_SLOT, Frames, Chosen)
	if not Captured then
		return nil, Problem
	end
	local Data, ReadProblem = Control.ReadSlot(TEMPORARY_SLOT)
	Control.ResetSlot(TEMPORARY_SLOT)
	return Data, ReadProblem
end

return Control
