--!strict
--!optimize 2

--[=[
	LogConfig: what LibMP's log iterator takes, under LibMP's field names, and what it becomes. Problem names the
	first field a config gets wrong. Options turns the thread, group and timer lists into Filter's sets, so the
	rules for them have one home. FrameRange fits the frames asked for into the frames the session holds: 0, or a
	frame outside the session, means the session's own first or last frame. Source is how the iterator reaches
	the session without requiring it

	Return type: the LogConfig module table
	Example usage:
		local Problem = LogConfig.Problem({ SkipGpuThreads = true })
		local First, Last = LogConfig.FrameRange(0, 0, Source)
--]=]

local Container = require("./Container")
local Descriptors = require("./Descriptors")
local Filter = require("./Filter")
local Timeline = require("./Timeline")

export type Source = {
	Blocks: Container.Container,
	GpuThread: () -> number,
	FrameRange: () -> (number, number),
	Frame: (Id: number) -> Descriptors.Frame?,
	Label: (Offset: number) -> string?,
	ThreadIds: () -> { number },
	TimerIdsInGroup: (GroupId: number) -> { number },
}

export type Config = {
	StartFrameId: number?,
	EndFrameId: number?,
	SkipGpuThreads: boolean?,
	SkipEvents: boolean?,
	SkipPausedFrames: boolean?,
	SkipFrameBoundaries: boolean?,
	SkipTimestampNormalization: boolean?,
	SkipThreadStackResume: boolean?,
	SkipThreadStackDepthSync: boolean?,
	EmitThreadFrameEnd: boolean?,
	TrackScopeLabels: boolean?,
	ThreadIds: { number }?,
	GroupIds: { number }?,
	TimerIds: { number }?,
	SkipTimerIds: { number }?,
}

local SWITCHES: { [string]: boolean } = {
	SkipGpuThreads = true,
	SkipEvents = true,
	SkipPausedFrames = true,
	SkipFrameBoundaries = true,
	SkipTimestampNormalization = true,
	SkipThreadStackResume = true,
	SkipThreadStackDepthSync = true,
	EmitThreadFrameEnd = true,
	TrackScopeLabels = true,
}
local FRAME_IDS: { [string]: boolean } = { StartFrameId = true, EndFrameId = true }
local LISTS: { [string]: boolean } = { ThreadIds = true, GroupIds = true, TimerIds = true, SkipTimerIds = true }

local LogConfig = {}

local function ListProblem(Key: string, Value: unknown): string?
	if type(Value) ~= "table" then
		return `takes {Key} as a list of ids, not {Value}`
	end
	for _, Id in Value :: { unknown } do
		if type(Id) ~= "number" then
			return `takes {Key} as a list of ids, and {Id} is not an id`
		end
	end
	return nil
end

function LogConfig.Problem(Config: unknown): string?
	if type(Config) ~= "table" then
		return `takes a config table, not {Config}`
	end

	for Key, Value in Config :: { [unknown]: unknown } do
		local Name = if type(Key) == "string" then Key else ""
		if SWITCHES[Name] then
			if type(Value) ~= "boolean" then
				return `takes {Name} as true or false, not {Value}`
			end
		elseif FRAME_IDS[Name] then
			if type(Value) ~= "number" or Value ~= math.floor(Value) or Value < 0 then
				return `takes {Name} as a whole frame id, not {Value}`
			end
		elseif LISTS[Name] then
			local Problem = ListProblem(Name, Value)
			if Problem then
				return Problem
			end
		else
			return `takes no config field named {Key}`
		end
	end
	return nil
end

function LogConfig.Options(Config: Config, Source: Source, GpuThread: number): Timeline.Options
	return Filter.Options({
		Threads = Config.ThreadIds,
		Timers = Config.TimerIds,
		Groups = Config.GroupIds,
		SkipTimers = Config.SkipTimerIds,
		SkipGpu = Config.SkipGpuThreads,
	}, GpuThread, Source.ThreadIds, Source.TimerIdsInGroup)
end

function LogConfig.FrameRange(First: number, Last: number, Source: Source): (number, number)
	local Lowest, Highest = Source.FrameRange()
	return if First > 0 and First >= Lowest then First else Lowest,
		if Last > 0 and Last <= Highest then Last else Highest
end

return LogConfig
