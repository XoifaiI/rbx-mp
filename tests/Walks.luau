--[=[
	Walks tests: each capture's timeline against LibMP 1.1. Scopes are built here from LibMP's enter and leave
	rows (*.entries: 7 doubles a row, FrameId, ThreadId, raw type, TimerId, Timestamp, Depth, Kind 1 enter 2
	leave) by the timeline's rules, and the scopes LibMP's iterator saw open at either edge must be the ones cut.
	Labels and events must give LibMP's text, decoded payloads and enclosing timer, compared as a digest of one
	line each, and asking for them must not change the scopes. Each filter must keep the rows LibMP's iterator
	keeps under the same configuration

	Run from the project root: zune run tests/Walks.luau
	Interpreted as well: zune run --no-jit tests/Walks.luau
--]=]

local MicroProfile = require("../src")

local fs = zune.fs
local json = zune.serde.json

local ScopeLayout = MicroProfile.ScopeLayout
local LabelLayout = MicroProfile.LabelLayout
local EventLayout = MicroProfile.EventLayout

local FIXTURES = "tests/fixtures/"
local GPU_TICK_SLACK = 2 ^ 11
local TICK_RANGE = 2 ^ 48
local ROW_SIZE = 56
local ENTER = 1
local LEAVE = 2

type Row = { Frame: number, Thread: number, Timer: number, Timestamp: number, Kind: number }
type Scope = {
	Thread: number,
	Timer: number,
	Frame: number,
	Depth: number,
	Start: number,
	Duration: number,
	IsOpenAtStart: boolean,
	IsOpenAtEnd: boolean,
}

local Failures = 0
local Passes = 0

local function Check(Name: string, Condition: boolean, Detail: string?)
	if Condition then
		Passes += 1
		return
	end
	Failures += 1
	print(`FAIL {Name}{if Detail then ": " .. Detail else ""}`)
end

local function ReadFixture(Name: string): buffer
	return fs.readFile(FIXTURES .. Name, true) :: buffer
end

local function Digest(Text: string): number
	local Hash = 2166136261
	for Index = 1, #Text do
		Hash = bit32.bxor(Hash, string.byte(Text, Index))
		Hash = bit32.bor(bit32.lshift(Hash, 24) + Hash * 403, 0)
	end
	return Hash
end

local function Ticks(From: number, To: number): number
	local Difference = (To - From) % TICK_RANGE
	return if Difference >= TICK_RANGE / 2 then Difference - TICK_RANGE else Difference
end

local function ReadRows(Data: buffer): { Row }
	local Rows: { Row } = {}
	for At = 0, buffer.len(Data) - ROW_SIZE, ROW_SIZE do
		local Kind = buffer.readf64(Data, At + 48)
		if Kind == ENTER or Kind == LEAVE then
			table.insert(Rows, {
				Frame = buffer.readf64(Data, At),
				Thread = buffer.readf64(Data, At + 8),
				Timer = buffer.readf64(Data, At + 24),
				Timestamp = buffer.readf64(Data, At + 32),
				Kind = Kind,
			})
		end
	end
	return Rows
end

local function Expect(Rows: { Row }, Answers: any, GpuThread: number): { Scope }
	local Frames = {}
	for _, Frame in Answers.Frames do
		Frames[Frame.FrameId] = Frame
	end
	local function Edge(Frame: any, Thread: number, IsEnd: boolean): number
		local IsGpu = Thread == GpuThread
		local Tick = if IsEnd
			then (if IsGpu then Frame.TickEndGpu else Frame.TickEndCpu)
			else (if IsGpu then Frame.TickStartGpu else Frame.TickStartCpu)
		return Tick % TICK_RANGE
	end

	local Scopes: { Scope } = {}
	local Stacks: { [number]: { Scope } } = {}
	local Bases: { [number]: number } = {}
	local First = Frames[Answers.FrameIdMin]
	local Last = First

	local function Close()
		for Thread, Stack in Stacks do
			for _, Open in Stack do
				Open.IsOpenAtEnd = true
				Open.Duration = Ticks(Open.Start, Edge(Last, Thread, true))
			end
		end
		table.clear(Stacks)
		table.clear(Bases)
	end

	for _, Row in Rows do
		local Frame = Frames[Row.Frame]
		if Frame ~= Last then
			if Frame.FrameAbsoluteId ~= Last.FrameAbsoluteId + 1 then
				Close()
				First = Frame
			end
			Last = Frame
		end

		local Stack = Stacks[Row.Thread] or {}
		Stacks[Row.Thread] = Stack
		local Base = Bases[Row.Thread] or 0
		if Row.Kind == ENTER then
			local Opened: Scope = {
				Thread = Row.Thread,
				Timer = Row.Timer,
				Frame = Row.Frame,
				Depth = Base + #Stack,
				Start = Row.Timestamp % TICK_RANGE,
				Duration = 0,
				IsOpenAtStart = false,
				IsOpenAtEnd = false,
			}
			table.insert(Scopes, Opened)
			table.insert(Stack, Opened)
		elseif #Stack > 0 then
			local Closed = table.remove(Stack) :: Scope
			Closed.Duration = Ticks(Closed.Start, Row.Timestamp % TICK_RANGE)
		else
			Bases[Row.Thread] = Base - 1
			local Start = Edge(First, Row.Thread, false)
			table.insert(Scopes, {
				Thread = Row.Thread,
				Timer = Row.Timer,
				Frame = First.FrameId,
				Depth = Base - 1,
				Start = Start,
				Duration = Ticks(Start, Row.Timestamp % TICK_RANGE),
				IsOpenAtStart = true,
				IsOpenAtEnd = false,
			})
		end
	end
	Close()
	return Scopes
end

local function ScopeAt(Found: MicroProfile.Timeline, Index: number): Scope
	local At = (Index - 1) * ScopeLayout.Size
	local Records = Found.Scopes
	return {
		Thread = buffer.readu32(Records, At + ScopeLayout.Thread),
		Timer = buffer.readu32(Records, At + ScopeLayout.Timer),
		Frame = buffer.readu32(Records, At + ScopeLayout.Frame),
		Depth = buffer.readi16(Records, At + ScopeLayout.Depth),
		Start = buffer.readf64(Records, At + ScopeLayout.Start),
		Duration = buffer.readf64(Records, At + ScopeLayout.Duration),
		IsOpenAtStart = buffer.readu8(Records, At + ScopeLayout.IsOpenAtStart) == 1,
		IsOpenAtEnd = buffer.readu8(Records, At + ScopeLayout.IsOpenAtEnd) == 1,
	}
end

local function CompareScopes(Name: string, Found: MicroProfile.Timeline, Expected: { Scope }, GpuThread: number)
	Check(`{Name} scope count`, Found.ScopeCount == #Expected, `{Found.ScopeCount} vs {#Expected}`)
	local Mismatches = 0
	for Index, Wanted in Expected do
		local Got = ScopeAt(Found, Index)
		local Slack = if Wanted.Thread == GpuThread then GPU_TICK_SLACK else 0
		local Matches = Got.Thread == Wanted.Thread
			and Got.Timer == Wanted.Timer
			and Got.Frame == Wanted.Frame
			and Got.Depth == Wanted.Depth
			and Got.IsOpenAtStart == Wanted.IsOpenAtStart
			and Got.IsOpenAtEnd == Wanted.IsOpenAtEnd
			and math.abs(Got.Start - Wanted.Start) <= Slack
			and math.abs(Got.Duration - Wanted.Duration) <= Slack
		if not Matches then
			Mismatches += 1
			if Mismatches <= 3 then
				print(`  scope {Index}: got {json.encode(Got)}`)
				print(`  expected {json.encode(Wanted)}`)
			end
		end
	end
	Check(`{Name} scopes match`, Mismatches == 0, `{Mismatches} differ`)
end

local function CheckEdges(Name: string, Found: MicroProfile.Timeline, Answers: any)
	local AtStart: { string }, AtEnd: { Scope } = {}, {}
	for Index = 1, Found.ScopeCount do
		local Scope = ScopeAt(Found, Index)
		if Scope.IsOpenAtStart then
			table.insert(AtStart, `{Scope.Thread}|{Scope.Timer}`)
		end
		if Scope.IsOpenAtEnd then
			table.insert(AtEnd, Scope)
		end
	end

	local Underflows = {}
	for _, Underflow in Answers.Underflows do
		table.insert(Underflows, `{Underflow.Thread}|{Underflow.Timer}`)
	end
	Check(`{Name} cut at the start`, table.concat(AtStart, ",") == table.concat(Underflows, ","), `{#AtStart}`)

	table.sort(AtEnd, function(First: Scope, Second: Scope): boolean
		if First.Thread ~= Second.Thread then
			return First.Thread < Second.Thread
		end
		return First.Depth < Second.Depth
	end)
	local Open = table.clone(Answers.OpenAtEnd)
	table.sort(Open, function(First: any, Second: any): boolean
		if First.Thread ~= Second.Thread then
			return First.Thread < Second.Thread
		end
		return First.Level < Second.Level
	end)
	local Same = #AtEnd == #Open
	for Index, Wanted in Open do
		local Got = AtEnd[Index]
		Same = Same and Got ~= nil and Got.Thread == Wanted.Thread and Got.Timer == Wanted.Timer
		Same = Same and Got.Frame == Wanted.Frame
	end
	Check(`{Name} cut at the end`, Same, `{#AtEnd} vs {#Open}`)
end

local function EnclosingTimer(Found: MicroProfile.Timeline, Scope: number): number
	if Scope == 0 then
		return 0
	end
	local Enclosing = ScopeAt(Found, Scope)
	return if Enclosing.IsOpenAtStart then 0 else Enclosing.Timer
end

local function CheckLabels(Name: string, Profile: MicroProfile.Profile, Found: MicroProfile.Timeline, Answers: any)
	local Lines: { string } = {}
	for Index = 0, Found.LabelCount - 1 do
		local At = Index * LabelLayout.Size
		local Records = Found.Labels
		local Frame = buffer.readu32(Records, At + LabelLayout.Frame)
		local Thread = buffer.readu32(Records, At + LabelLayout.Thread)
		local Timer = EnclosingTimer(Found, buffer.readu32(Records, At + LabelLayout.Scope))
		local IsLiteral = buffer.readu8(Records, At + LabelLayout.IsLiteral) == 1
		local Text = Profile:Label(buffer.readf64(Records, At + LabelLayout.Offset))
		Lines[Index + 1] = `{Frame}|{Thread}|{Timer}|{IsLiteral}|{Text or "<nil>"}`
		local Known = Answers.Labels.First[Index + 1]
		if Known then
			local Same = Known.Frame == Frame and Known.Thread == Thread and Known.Text == Text and Known.Timer == Timer
			Check(`{Name} label {Index + 1}`, Same, Lines[Index + 1])
		end
	end
	Check(`{Name} label count`, Found.LabelCount == Answers.Labels.Count, `{Found.LabelCount}`)
	Check(`{Name} labels match`, Digest(table.concat(Lines, "\n")) == Answers.Labels.Digest)
end

local function CheckEvents(Name: string, Found: MicroProfile.Timeline, Answers: any)
	local Lines: { string } = {}
	for Index = 0, Found.EventCount - 1 do
		local At = Index * EventLayout.Size
		local Records = Found.Events
		local Extra = {}
		for Byte = 0, buffer.readu8(Records, At + EventLayout.ExtraLength) - 1 do
			table.insert(Extra, string.format("%02x", buffer.readu8(Records, At + EventLayout.Extra + Byte)))
		end
		local Parts: { number | string } = {
			buffer.readu32(Records, At + EventLayout.Frame),
			buffer.readu32(Records, At + EventLayout.Thread),
			buffer.readu8(Records, At + EventLayout.Type),
			buffer.readf64(Records, At + EventLayout.Data),
			table.concat(Extra),
			buffer.readu8(Records, At + EventLayout.HasComment),
			buffer.readf64(Records, At + EventLayout.Comment),
			buffer.readu8(Records, At + EventLayout.CommentIsGlobal),
			buffer.readu8(Records, At + EventLayout.CommentIsLiteral),
			EnclosingTimer(Found, buffer.readu32(Records, At + EventLayout.Scope)),
		}
		Lines[Index + 1] = table.concat(Parts, "|")
		local Known = Answers.Events.First[Index + 1]
		if Known then
			Check(`{Name} event {Index + 1}`, Known == Lines[Index + 1], `{Lines[Index + 1]} vs {Known}`)
		end
	end
	Check(`{Name} event count`, Found.EventCount == Answers.Events.Count, `{Found.EventCount}`)
	Check(`{Name} events match`, Digest(table.concat(Lines, "\n")) == Answers.Events.Digest)
end

local function Kept(Rows: { Row }, Config: any, Profile: MicroProfile.Profile): { Row }
	local Threads: { [number]: boolean }? = nil
	if Config.ThreadIds and #Config.ThreadIds > 0 then
		Threads = {}
		for _, Id in Config.ThreadIds do
			(Threads :: any)[Id] = true
		end
	elseif Config.SkipGpuThreads then
		Threads = {}
		for _, Id in Profile:ThreadIds() do
			(Threads :: any)[Id] = Id ~= Profile.GpuThread
		end
	end

	local Wanted: { [number]: boolean }? = nil
	for _, Id in Config.TimerIds or {} do
		Wanted = Wanted or {}
		(Wanted :: any)[Id] = true
	end
	for _, GroupId in Config.GroupIds or {} do
		for _, Id in Profile:TimerIdsInGroup(GroupId) do
			Wanted = Wanted or {}
			(Wanted :: any)[Id] = true
		end
	end
	local Skipped = {}
	for _, Id in Config.SkipTimerIds or {} do
		Skipped[Id] = true
	end

	local Result = {}
	for _, Row in Rows do
		local ThreadKept = not Threads or Threads[Row.Thread]
		local TimerKept = (not Wanted or Wanted[Row.Timer]) and not Skipped[Row.Timer]
		if ThreadKept and TimerKept then
			table.insert(Result, Row)
		end
	end
	return Result
end

local function CheckFilters(Name: string, Profile: MicroProfile.Profile, Rows: { Row }, Answers: any)
	for Index, Case in Answers.Filters do
		local Config = Case.Filter
		local Filtered = Kept(Rows, Config, Profile)
		local Lines = table.create(#Filtered)
		for Row, Value in Filtered do
			Lines[Row] = `{Value.Frame}|{Value.Thread}|{Value.Timer}|{Value.Kind}|{Value.Timestamp}`
		end
		Check(`{Name} filter {Index} rows`, #Filtered == Case.Rows, `{#Filtered} vs {Case.Rows}`)
		Check(`{Name} filter {Index} keeps LibMP's rows`, Digest(table.concat(Lines, "\n")) == Case.Digest)

		local Found, Problem = Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, {
			Threads = Config.ThreadIds,
			SkipGpu = Config.SkipGpuThreads,
			Groups = Config.GroupIds,
			Timers = Config.TimerIds,
			SkipTimers = Config.SkipTimerIds,
		})
		if not Found then
			Check(`{Name} filter {Index} walks`, false, Problem)
			continue
		end
		CompareScopes(`{Name} filter {Index}`, Found, Expect(Filtered, Answers, Profile.GpuThread), Profile.GpuThread)
	end
end

local function CheckCapture(Name: string, File: string)
	local Answers = json.decode(buffer.tostring(ReadFixture(`{Name}.json`)))
	local Rows = ReadRows(ReadFixture(`{Name}.entries`))
	local Profile, Problem = MicroProfile.Open(ReadFixture(File))
	if not Profile then
		Check(`{File} opens`, false, Problem)
		return
	end

	local Found, WalkProblem = Profile:Timeline(Profile.FirstFrame, Profile.LastFrame)
	local Full = Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, { WithLabels = true, WithEvents = true })
	if not Found or not Full then
		Check(`{File} walks`, false, WalkProblem)
		return
	end
	local Expected = Expect(Rows, Answers, Profile.GpuThread)
	CompareScopes(File, Found, Expected, Profile.GpuThread)
	CompareScopes(`{File} with labels and events`, Full, Expected, Profile.GpuThread)
	Check(`{File} keeps no labels or events unasked`, Found.LabelCount == 0 and Found.EventCount == 0)
	CheckEdges(File, Found, Answers)
	CheckLabels(File, Profile, Full, Answers)
	CheckEvents(File, Full, Answers)
	CheckFilters(File, Profile, Rows, Answers)
end

CheckCapture("capture", "capture.gprx")
CheckCapture("live", "live.gprx")
CheckCapture("capture", "capture.lz4.gprx")
CheckCapture("capture", "capture.x.html")

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
