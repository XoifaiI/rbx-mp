--!strict
--!optimize 2

--[=[
	ThreadStack: one thread's open scopes as LibMP's log iterator keeps them. Depth counts every scope open,
	without limit, but only the first 49 levels are recorded, in 50 element records reused in place; entering
	the 50th level already counts as overflowed. A leave at depth 0 keeps depth at 0 and marks the stack
	underflowed until the next enter. DepthAbsolute counts every enter and leave since the last sync, and
	DepthAbsoluteMin is the lowest it reached after a leave. Each element keeps up to 16 labels as their label
	buffer offsets, 0 for a literal label; a leave does not clear them, the next enter at that level does

	Return type: the ThreadStack module table
	Example usage:
		local Stack = ThreadStack.New()
		local Previous = ThreadStack.Enter(Stack, FrameId, TimerId, Locator, Timestamp)
--]=]

export type Element = {
	EnterFrameId: number,
	EnterTimerId: number,
	EnterEntryLocator: number,
	EnterTimestamp: number,
	EnterTimestampFrameLocal: number,
	LabelCount: number,
	Labels: { number },
}

export type ThreadStack = {
	Depth: number,
	DepthAbsolute: number,
	DepthAbsoluteMin: number,
	IsUnderflowed: boolean,
	IsOverflowed: boolean,
	WasOverflowed: boolean,
	PrevTimestamp: number,
	Elements: { Element },
}

local ELEMENT_COUNT = 50
local LABELS_PER_SCOPE = 16

local ThreadStack = {}

ThreadStack.ELEMENT_COUNT = ELEMENT_COUNT

function ThreadStack.New(): ThreadStack
	local Elements = table.create(ELEMENT_COUNT) :: { Element }
	for Level = 1, ELEMENT_COUNT do
		Elements[Level] = {
			EnterFrameId = 0,
			EnterTimerId = 0,
			EnterEntryLocator = 0,
			EnterTimestamp = 0,
			EnterTimestampFrameLocal = 0,
			LabelCount = 0,
			Labels = table.create(LABELS_PER_SCOPE, 0),
		}
	end
	return {
		Depth = 0,
		DepthAbsolute = 0,
		DepthAbsoluteMin = 0,
		IsUnderflowed = false,
		IsOverflowed = false,
		WasOverflowed = false,
		PrevTimestamp = 0,
		Elements = Elements,
	}
end

function ThreadStack.Reset(self: ThreadStack)
	self.Depth = 0
	self.DepthAbsolute = 0
	self.DepthAbsoluteMin = 0
	self.IsUnderflowed = false
	self.IsOverflowed = false
	self.WasOverflowed = false
	self.PrevTimestamp = 0
end

function ThreadStack.SyncDepth(self: ThreadStack)
	self.DepthAbsolute = self.Depth
	self.DepthAbsoluteMin = 0
end

function ThreadStack.MarkFrameStart(self: ThreadStack, FrameStart: number)
	for Level = 1, math.min(self.Depth, ELEMENT_COUNT) do
		self.Elements[Level].EnterTimestampFrameLocal = FrameStart
	end
end

@native
function ThreadStack.Enter(
	self: ThreadStack,
	FrameId: number,
	TimerId: number,
	Locator: number,
	Timestamp: number
): number
	local Previous = self.PrevTimestamp
	self.PrevTimestamp = Timestamp
	self.WasOverflowed = self.IsOverflowed

	local Depth = self.Depth + 1
	self.Depth = Depth
	self.DepthAbsolute += 1
	self.IsUnderflowed = false
	self.IsOverflowed = Depth >= ELEMENT_COUNT
	if Depth < ELEMENT_COUNT then
		local Element = self.Elements[Depth]
		Element.EnterFrameId = FrameId
		Element.EnterTimerId = TimerId
		Element.EnterEntryLocator = Locator
		Element.EnterTimestamp = Timestamp
		Element.EnterTimestampFrameLocal = Timestamp
		Element.LabelCount = 0
	end
	return Previous
end

@native
function ThreadStack.Leave(self: ThreadStack, Timestamp: number): number
	local Previous = self.PrevTimestamp
	self.PrevTimestamp = Timestamp
	self.WasOverflowed = self.IsOverflowed

	if self.Depth > 0 then
		self.Depth -= 1
	else
		self.IsUnderflowed = true
	end
	local Absolute = self.DepthAbsolute - 1
	self.DepthAbsolute = Absolute
	if Absolute < self.DepthAbsoluteMin then
		self.DepthAbsoluteMin = Absolute
	end
	self.IsOverflowed = self.Depth >= ELEMENT_COUNT
	return Previous
end

function ThreadStack.AddLabel(self: ThreadStack, Offset: number)
	local Depth = self.Depth
	if Depth == 0 or Depth >= ELEMENT_COUNT then
		return
	end
	local Element = self.Elements[Depth]
	if Element.LabelCount < LABELS_PER_SCOPE then
		Element.LabelCount += 1
		Element.Labels[Element.LabelCount] = Offset
	end
end

return ThreadStack
