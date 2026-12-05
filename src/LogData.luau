--!strict
--!optimize 2

--[=[
	LogData: the record a log iterator keeps. State is what each step reports, under LibMP's names, written in
	place, so a field a step does not set keeps an earlier step's value. The rest is where the walk stands: the
	frame range, the frame and thread log loaded, the entry reached, each thread's ThreadStack, the epochs that
	put the top 16 bits back on the frame's timestamps, and where the last run ended, so a run that picks up
	right after it keeps its stacks. ClearState empties State as LibMP does when a run starts

	Return type: the LogData module table
	Example usage:
		local Data = LogData.New(Source, Config)
		LogData.ClearState(Data.State)
--]=]

local Descriptors = require("./Descriptors")
local LogConfig = require("./LogConfig")
local ThreadStack = require("./ThreadStack")

type Frame = Descriptors.Frame
type ThreadStack = ThreadStack.ThreadStack

export type State = {
	Started: boolean,
	Finished: boolean,
	FrameId: number,
	FrameAbsoluteId: number,
	ThreadId: number,
	IsGpuThread: boolean,
	TimerId: number,
	Timestamp: number,
	TimestampGpu: number,
	FrameChanged: boolean,
	ThreadChanged: boolean,
	IsEnter: boolean,
	IsExit: boolean,
	IsLabel: boolean,
	IsEvent: boolean,
	IsUnknown: boolean,
	IsFrameBoundary: boolean,
	IsFrameStitching: boolean,
	IsThreadFrameEnd: boolean,
	ThreadStackDepth: number,
	ThreadStackIsUnderflowed: boolean,
	ThreadStackIsOverflowed: boolean,
	ThreadStackWasOverflowed: boolean,
	ThreadPrevTimestamp: number,
	EntryLocator: number,
	EntryTypeRaw: number,
	EventType: number,
}

export type Epoch = {
	Top: number,
	IsSafe: boolean,
	SkipsNormalization: boolean,
}

export type Data = {
	State: State,
	Source: LogConfig.Source,
	Config: LogConfig.Config,
	Stacks: { [number]: ThreadStack },
	IsConfigApplied: boolean,
	Threads: { [number]: boolean }?,
	Timers: buffer?,
	GpuThread: number,
	OverrideFirst: number?,
	OverrideLast: number?,
	FirstFrame: number,
	LastFrame: number,
	ProcessedEnd: number,
	ProcessedLastAbsoluteId: number,

	FrameId: number,
	LoadedFrameId: number,
	Frame: Frame?,
	IsStitch: boolean,
	IsPostprocessed: boolean,
	IsPreFinished: boolean,
	LastAbsoluteId: number,
	CpuEpoch: Epoch,
	GpuEpoch: Epoch,
	PendingFrameChanged: boolean,
	PendingThreadChanged: boolean,

	LogIndex: number,
	LoadedLogIndex: number,
	ThreadId: number,
	Stack: ThreadStack?,
	IsInLog: boolean,
	LogAt: number,
	LogLocator: number,
	LogEntryCount: number,
	EntryIndex: number,
	TickStart: number,
	Epoch: Epoch,
	IsThreadFrameEndSent: boolean,
	ReportCount: number,
	WasEvent: boolean,
	StepAt: number?,
	StepIndex: number,
	StepEntryCount: number,
}

local LogData = {}

LogData.NO_LOG = -1
LogData.UNNORMALIZED = table.freeze({ Top = 0, IsSafe = true, SkipsNormalization = true }) :: Epoch

function LogData.ClearState(State: State)
	State.Started = false
	State.Finished = false
	State.FrameId = 0
	State.FrameAbsoluteId = 0
	State.ThreadId = 0
	State.IsGpuThread = false
	State.TimerId = 0
	State.Timestamp = 0
	State.TimestampGpu = 0
	State.FrameChanged = false
	State.ThreadChanged = false
	State.IsEnter = false
	State.IsExit = false
	State.IsLabel = false
	State.IsEvent = false
	State.IsUnknown = false
	State.IsFrameBoundary = false
	State.IsFrameStitching = false
	State.IsThreadFrameEnd = false
	State.ThreadStackDepth = 0
	State.ThreadStackIsUnderflowed = false
	State.ThreadStackIsOverflowed = false
	State.ThreadStackWasOverflowed = false
	State.ThreadPrevTimestamp = 0
	State.EntryLocator = 0
	State.EntryTypeRaw = 0
	State.EventType = 0
end

function LogData.New(Source: LogConfig.Source, Config: LogConfig.Config): Data
	local State = {} :: State
	LogData.ClearState(State)
	return {
		State = State,
		Source = Source,
		Config = table.clone(Config),
		Stacks = {},
		IsConfigApplied = false,
		Threads = nil,
		Timers = nil,
		GpuThread = 0,
		OverrideFirst = nil,
		OverrideLast = nil,
		FirstFrame = 0,
		LastFrame = 0,
		ProcessedEnd = 0,
		ProcessedLastAbsoluteId = 0,

		FrameId = 0,
		LoadedFrameId = 0,
		Frame = nil,
		IsStitch = false,
		IsPostprocessed = false,
		IsPreFinished = false,
		LastAbsoluteId = 0,
		CpuEpoch = { Top = 0, IsSafe = false, SkipsNormalization = false },
		GpuEpoch = { Top = 0, IsSafe = false, SkipsNormalization = false },
		PendingFrameChanged = false,
		PendingThreadChanged = false,

		LogIndex = 0,
		LoadedLogIndex = LogData.NO_LOG,
		ThreadId = 0,
		Stack = nil,
		IsInLog = false,
		LogAt = 0,
		LogLocator = 0,
		LogEntryCount = 0,
		EntryIndex = 0,
		TickStart = 0,
		Epoch = LogData.UNNORMALIZED,
		IsThreadFrameEndSent = false,
		ReportCount = 0,
		WasEvent = false,
		StepAt = nil,
		StepIndex = 0,
		StepEntryCount = 0,
	}
end

return LogData
