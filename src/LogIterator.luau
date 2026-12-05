--!strict
--!optimize 2

--[=[
	LogIterator: steps through the thread logs of a run of frames one entry at a time, as LibMP's LogIterator
	does. Each step writes State in place; LogData says what it holds and LogWalk how the steps come. A RewindTo
	the frames just after a finished run carries each thread's stack on, so a run can go segment by segment.
	After an entry step, Entry gives each of its words as two u32 halves and Label the text of a label entry.
	Each thread keeps its open scopes, and with TrackScopeLabels each scope's labels; a scope past the 49th
	level is counted but not kept. Levels count from 0, and entries and labels from 1

	Return type: the LogIterator class
	Example usage:
		local Steps = LogIterator.New(Source, { SkipGpuThreads = true })
		while Steps:Step() do print(Steps.State.TimerId, Steps.State.Timestamp) end
--]=]

local LogConfig = require("./LogConfig")
local LogData = require("./LogData")
local LogEntry = require("./LogEntry")
local LogWalk = require("./LogWalk")
local ThreadStack = require("./ThreadStack")

type Data = LogData.Data
type ThreadStack = ThreadStack.ThreadStack
type Element = ThreadStack.Element

export type Source = LogConfig.Source
export type Config = LogConfig.Config
export type State = LogData.State

type LogIteratorImpl = {
	__index: LogIteratorImpl,
	New: (Source: Source, Config: Config) -> LogIterator,
	Problem: (Config: unknown) -> string?,
	Step: (self: Data) -> boolean,
	Rewind: (self: Data) -> (),
	RewindTo: (self: Data, First: number, Last: number) -> (),
	EntryCount: (self: Data) -> number,
	Entry: (self: Data, Index: number) -> (number?, number?),
	Label: (self: Data) -> string?,
	ThreadStack: (self: Data, ThreadId: number) -> ThreadStack?,
	StackElement: (self: Data, ThreadId: number, Level: number) -> Element?,
	CurrentStackElement: (self: Data, Level: number) -> Element?,
	ScopeLabelCount: (self: Data, ThreadId: number, Level: number) -> number,
	ScopeLabel: (self: Data, ThreadId: number, Level: number, Index: number) -> string?,
	CurrentScopeLabelCount: (self: Data) -> number,
	CurrentScopeLabel: (self: Data, Index: number) -> string?,
}

export type LogIterator = setmetatable<Data, LogIteratorImpl>

local HIGH_WORD = 2 ^ 32
local ENTRY_SIZE = LogEntry.ENTRY_SIZE
local ELEMENT_COUNT = ThreadStack.ELEMENT_COUNT

local LogIterator = {} :: LogIteratorImpl
LogIterator.__index = LogIterator

LogIterator.Problem = LogConfig.Problem
LogIterator.Step = LogWalk.Step

function LogIterator.New(Source: Source, Config: Config): LogIterator
	return setmetatable(LogData.New(Source, Config), LogIterator) :: LogIterator
end

function LogIterator.Rewind(self: Data)
	LogWalk.Rewind(self, false)
end

function LogIterator.RewindTo(self: Data, First: number, Last: number)
	LogWalk.RewindTo(self, First, Last)
end

function LogIterator.EntryCount(self: Data): number
	if not self.StepAt or self.StepIndex + self.StepEntryCount > self.LogEntryCount then
		return 0
	end
	return self.StepEntryCount
end

function LogIterator.Entry(self: Data, Index: number): (number?, number?)
	local At = self.StepAt
	if not At or Index < 1 or Index > LogIterator.EntryCount(self) then
		return nil, nil
	end
	local Data = self.Source.Blocks.Data
	local Word = At + (Index - 1) * ENTRY_SIZE
	return buffer.readu32(Data, Word), buffer.readu32(Data, Word + 4)
end

local function LabelText(self: Data, Offset: number): string?
	if Offset == 0 then
		return nil
	end
	return self.Source.Label(Offset)
end

function LogIterator.Label(self: Data): string?
	local At = self.StepAt
	if not At or not self.State.IsLabel then
		return nil
	end
	local Data = self.Source.Blocks.Data
	local High = buffer.readu32(Data, At + 4)
	if bit32.rshift(High, 29) ~= LogEntry.LABEL then
		return nil
	end
	return LabelText(self, buffer.readu32(Data, At) + bit32.band(High, 0xFFFF) * HIGH_WORD)
end

function LogIterator.ThreadStack(self: Data, ThreadId: number): ThreadStack?
	return self.Stacks[ThreadId]
end

function LogIterator.StackElement(self: Data, ThreadId: number, Level: number): Element?
	local Stack = self.Stacks[ThreadId]
	if not Stack or Level < 0 or Level >= ELEMENT_COUNT then
		return nil
	end
	return Stack.Elements[Level + 1]
end

function LogIterator.CurrentStackElement(self: Data, Level: number): Element?
	return LogIterator.StackElement(self, self.ThreadId, Level)
end

local function ScopeAt(self: Data, ThreadId: number, Level: number): Element?
	local Stack = self.Stacks[ThreadId]
	if not Stack or Level < 0 or Level >= math.min(Stack.Depth, ELEMENT_COUNT) then
		return nil
	end
	return Stack.Elements[Level + 1]
end

local function CurrentScope(self: Data): Element?
	local Stack = self.Stack
	if not Stack then
		return nil
	end

	local State = self.State
	local Depth = math.min(Stack.Depth, ELEMENT_COUNT)
	if State.IsExit then
		if State.ThreadStackIsUnderflowed or State.ThreadStackWasOverflowed or Depth >= ELEMENT_COUNT then
			return nil
		end
		return Stack.Elements[Depth + 1]
	end
	if Depth == 0 or State.ThreadStackIsOverflowed then
		return nil
	end
	return Stack.Elements[Depth]
end

local function ScopeLabelOf(self: Data, Scope: Element?, Index: number): string?
	if not Scope or Index < 1 or Index > Scope.LabelCount then
		return nil
	end
	return LabelText(self, Scope.Labels[Index])
end

function LogIterator.ScopeLabelCount(self: Data, ThreadId: number, Level: number): number
	local Scope = ScopeAt(self, ThreadId, Level)
	return if Scope then Scope.LabelCount else 0
end

function LogIterator.ScopeLabel(self: Data, ThreadId: number, Level: number, Index: number): string?
	return ScopeLabelOf(self, ScopeAt(self, ThreadId, Level), Index)
end

function LogIterator.CurrentScopeLabelCount(self: Data): number
	local Scope = CurrentScope(self)
	return if Scope then Scope.LabelCount else 0
end

function LogIterator.CurrentScopeLabel(self: Data, Index: number): string?
	return ScopeLabelOf(self, CurrentScope(self), Index)
end

return LogIterator
