--!strict
--!optimize 2

--[=[
	Filter: checks a timeline filter and turns it into the walk's options, by LibMP's iterator rules. Threads
	keeps only the threads listed; without it, SkipGpu keeps every thread but the GPU's. Timers and the timers
	of Groups together are the only timers kept, unless both come to nothing, and SkipTimers drops timers after
	that. A dropped timer's enters and leaves are passed over, so its scopes vanish and what they held moves up.
	Labels and events are kept only when WithLabels and WithEvents ask for them, as LibMP's scope labels are

	Return type: the Filter module table
	Example usage:
		local Problem = Filter.Problem(Chosen)
		local Options = Filter.Options(Chosen, GpuThread, ThreadIds, TimerIdsInGroup)
--]=]

local Timeline = require("./Timeline")

export type Filter = {
	Threads: { number }?,
	Timers: { number }?,
	Groups: { number }?,
	SkipTimers: { number }?,
	SkipGpu: boolean?,
	SkipPausedFrames: boolean?,
	WithLabels: boolean?,
	WithEvents: boolean?,
}

local TIMER_ID_COUNT = 8192
local LISTS: { [string]: boolean } = { Threads = true, Timers = true, Groups = true, SkipTimers = true }
local SWITCHES: { [string]: boolean } =
	{ SkipGpu = true, SkipPausedFrames = true, WithLabels = true, WithEvents = true }

local Filter = {}

function Filter.Problem(Chosen: unknown): string?
	if Chosen == nil then
		return nil
	end
	if type(Chosen) ~= "table" then
		return `takes a filter table, not {Chosen}`
	end

	for Key, Value in Chosen :: { [unknown]: unknown } do
		if type(Key) == "string" and SWITCHES[Key] then
			if type(Value) ~= "boolean" then
				return `takes {Key} as true or false, not {Value}`
			end
		elseif type(Key) == "string" and LISTS[Key] then
			if type(Value) ~= "table" then
				return `takes {Key} as a list of ids, not {Value}`
			end
			for _, Id in Value :: { unknown } do
				if type(Id) ~= "number" then
					return `takes {Key} as a list of ids, and {Id} is not an id`
				end
			end
		else
			return `takes no filter field named {Key}`
		end
	end
	return nil
end

local function ThreadsKept(Chosen: Filter, GpuThread: number, ThreadIds: () -> { number }): { [number]: boolean }?
	local Listed = Chosen.Threads
	if Listed and #Listed > 0 then
		local Kept = {}
		for _, Id in Listed do
			Kept[Id] = true
		end
		return Kept
	end
	if not Chosen.SkipGpu then
		return nil
	end

	local Kept = {}
	for _, Id in ThreadIds() do
		Kept[Id] = Id ~= GpuThread
	end
	return Kept
end

local function IsTimerId(Id: number): boolean
	return Id >= 0 and Id < TIMER_ID_COUNT and Id == math.floor(Id)
end

local function TimersKept(Chosen: Filter, TimerIdsInGroup: (GroupId: number) -> { number }): buffer?
	local Kept = table.clone(Chosen.Timers or {})
	for _, GroupId in Chosen.Groups or {} do
		local InGroup = TimerIdsInGroup(GroupId)
		table.move(InGroup, 1, #InGroup, #Kept + 1, Kept)
	end
	local Skipped = Chosen.SkipTimers or {}
	if #Kept == 0 and #Skipped == 0 then
		return nil
	end

	local Allowed = buffer.create(TIMER_ID_COUNT)
	buffer.fill(Allowed, 0, if #Kept > 0 then 0 else 1)
	for _, Id in Kept do
		if IsTimerId(Id) then
			buffer.writeu8(Allowed, Id, 1)
		end
	end
	for _, Id in Skipped do
		if IsTimerId(Id) then
			buffer.writeu8(Allowed, Id, 0)
		end
	end
	return Allowed
end

function Filter.Options(
	Chosen: Filter,
	GpuThread: number,
	ThreadIds: () -> { number },
	TimerIdsInGroup: (GroupId: number) -> { number }
): Timeline.Options
	return {
		GpuThread = GpuThread,
		Threads = ThreadsKept(Chosen, GpuThread, ThreadIds),
		Timers = TimersKept(Chosen, TimerIdsInGroup),
		SkipPausedFrames = Chosen.SkipPausedFrames == true,
		WithLabels = Chosen.WithLabels == true,
		WithEvents = Chosen.WithEvents == true,
	}
end

return Filter
