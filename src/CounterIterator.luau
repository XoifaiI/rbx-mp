--!strict
--!optimize 2

--[=[
	CounterIterator: walks the counter tree depth first, as LibMP's CounterIterator does, one counter a step.
	Each root is walked with its descendants and never its siblings; the roots are the ones given, in that
	order and unchecked, or else every counter with no parent, in counter id order. State is one table that
	each step writes in place. Level counts from 0 at the top of the whole tree, RelativeLevel from 0 at the
	root being walked. Stepping again after the walk ends starts it over. StackElement keeps the ids of the
	first 20 levels of the path to the current counter; levels below it keep whatever was there before

	Return type: the CounterIterator class
	Example usage:
		local Counters = CounterIterator.New(Source, { 12 })
		while Counters:Step() do print(Counters.State.CounterId, Counters.State.Level) end
--]=]

local Descriptors = require("./Descriptors")

type Counter = Descriptors.Counter

export type Source = {
	CounterIds: () -> { number },
	Counter: (Id: number) -> Counter?,
}

export type State = {
	Started: boolean,
	Finished: boolean,
	CounterId: number,
	ParentId: number,
	Level: number,
	RelativeLevel: number,
	RootLevel: number,
	IndexInSiblings: number,
	IsLeaf: boolean,
	HierarchyChanged: boolean,
	CounterStackIsOverflowed: boolean,
}

type Visit = {
	Id: number,
	FirstChild: number,
	Sibling: number,
	IndexInSiblings: number,
}

type Data = {
	State: State,
	Source: Source,
	RootsGiven: { number }?,
	Roots: { number }?,
	CounterCount: number,
	Path: { Visit },
	RootIndex: number,
	BaseDepth: number,
	PreviousLevel: number,
	PathIds: { number },
}

type CounterIteratorImpl = {
	__index: CounterIteratorImpl,
	New: (Source: Source, Roots: { number }?) -> CounterIterator,
	Step: (self: Data) -> boolean,
	Rewind: (self: Data) -> (),
	StackElement: (self: Data, Level: number) -> number?,
}

export type CounterIterator = setmetatable<Data, CounterIteratorImpl>

local PATH_IDS = 20

local CounterIterator = {} :: CounterIteratorImpl
CounterIterator.__index = CounterIterator

local function ClearState(State: State)
	State.Started = false
	State.Finished = false
	State.CounterId = 0
	State.ParentId = 0
	State.Level = 0
	State.RelativeLevel = 0
	State.RootLevel = 0
	State.IndexInSiblings = 0
	State.IsLeaf = false
	State.HierarchyChanged = false
	State.CounterStackIsOverflowed = false
end

function CounterIterator.New(Source: Source, Roots: { number }?): CounterIterator
	local State = {} :: State
	ClearState(State)
	local self: Data = {
		State = State,
		Source = Source,
		RootsGiven = if Roots and #Roots > 0 then table.clone(Roots) else nil,
		Roots = nil,
		CounterCount = 0,
		Path = {},
		RootIndex = 1,
		BaseDepth = 0,
		PreviousLevel = -1,
		PathIds = {},
	}
	return setmetatable(self, CounterIterator) :: CounterIterator
end

local function FindRoots(self: Data): { number }
	local Ids = self.Source.CounterIds()
	self.CounterCount = #Ids
	if self.RootsGiven then
		return self.RootsGiven
	end

	local Roots = {}
	for _, Id in Ids do
		local Counter = self.Source.Counter(Id)
		if Counter and Counter.Parent == 0 then
			table.insert(Roots, Id)
		end
	end
	return Roots
end

local function Push(self: Data, Id: number, Counter: Counter, IndexInSiblings: number): boolean
	if #self.Path >= self.CounterCount then
		return false
	end
	table.insert(self.Path, {
		Id = Id,
		FirstChild = Counter.FirstChild,
		Sibling = Counter.Sibling,
		IndexInSiblings = IndexInSiblings,
	})
	return true
end

local function PushAncestors(self: Data, Counter: Counter): boolean
	local Ancestors: { Visit } = {}
	local Parent = Counter.Parent
	while Parent > 0 do
		local Ancestor = self.Source.Counter(Parent)
		if not Ancestor or #Ancestors >= self.CounterCount then
			return false
		end
		table.insert(Ancestors, { Id = Parent, FirstChild = 0, Sibling = 0, IndexInSiblings = 0 })
		Parent = Ancestor.Parent
	end
	for Index = #Ancestors, 1, -1 do
		table.insert(self.Path, Ancestors[Index])
	end
	return true
end

local function Publish(self: Data, Id: number, Counter: Counter, IsNewRoot: boolean)
	local Path = self.Path
	local Depth = #Path
	local Level = Depth - 1
	local State = self.State
	State.CounterId = Id
	State.ParentId = Counter.Parent
	State.Level = Level
	State.RelativeLevel = if Depth > self.BaseDepth then Depth - self.BaseDepth - 1 else 0
	State.IndexInSiblings = Path[Depth].IndexInSiblings
	State.IsLeaf = Counter.FirstChild == 0
	State.HierarchyChanged = Level ~= self.PreviousLevel
	State.CounterStackIsOverflowed = Depth > PATH_IDS
	self.PreviousLevel = Level

	local From = if IsNewRoot then 1 else Depth
	for Index = From, math.min(Depth, PATH_IDS) do
		self.PathIds[Index] = Path[Index].Id
	end
end

local function NextRoot(self: Data): boolean
	local Roots = self.Roots :: { number }
	while self.RootIndex <= #Roots do
		local Id = Roots[self.RootIndex]
		local Counter = self.Source.Counter(Id)
		table.clear(self.Path)
		if Counter and PushAncestors(self, Counter) then
			self.BaseDepth = #self.Path
			self.State.RootLevel = self.BaseDepth
			if Push(self, Id, Counter, 0) then
				Publish(self, Id, Counter, true)
				return true
			end
		end
		self.RootIndex += 1
	end
	return false
end

local function NextNode(self: Data, Id: number, IndexInSiblings: number): boolean
	if Id == 0 then
		return false
	end
	local Counter = self.Source.Counter(Id)
	if not Counter or not Push(self, Id, Counter, IndexInSiblings) then
		return false
	end
	Publish(self, Id, Counter, false)
	return true
end

local function Finish(self: Data)
	self.State.Started = false
	self.State.Finished = true
end

function CounterIterator.Step(self: Data): boolean
	local State = self.State
	if not State.Started then
		ClearState(State)
		table.clear(self.Path)
		self.RootIndex = 1
		self.BaseDepth = 0
		self.PreviousLevel = -1
		if not self.Roots then
			self.Roots = FindRoots(self)
		end
		if NextRoot(self) then
			State.Started = true
			return true
		end
		Finish(self)
		return false
	end

	local Path = self.Path
	if NextNode(self, Path[#Path].FirstChild, 0) then
		return true
	end
	while #Path > self.BaseDepth do
		local Popped = table.remove(Path) :: Visit
		if #Path == self.BaseDepth then
			break
		end
		if NextNode(self, Popped.Sibling, Popped.IndexInSiblings + 1) then
			return true
		end
	end

	self.RootIndex += 1
	if NextRoot(self) then
		return true
	end
	Finish(self)
	return false
end

function CounterIterator.Rewind(self: Data)
	self.State.Started = false
	self.State.Finished = false
end

function CounterIterator.StackElement(self: Data, Level: number): number?
	if Level < 0 or Level >= PATH_IDS then
		return nil
	end
	return self.PathIds[Level + 1]
end

return CounterIterator
