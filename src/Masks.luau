--!strict
--!optimize 2

--[=[
	Masks: finds ids by name as LibMP does, with its two mask grammars. A name mask is alternatives split by |,
	each matched against the whole name, where * is any run and ? or # one character. A counter mask is a path
	of such segments split by / or \, matched against a counter and its ancestors: ** spans any number of them,
	a leading / anchors at a root, and a trailing $ asks for a leaf. Results come alternative by alternative in
	id order, duplicates kept. Without case sensitivity names compare in ASCII lower case

	Return type: the Masks module table
	Example usage:
		local Ids = Masks.FindNamed("Render*|$Script", false, TimerIds, NameOf)
		local Leaves = Masks.FindCounters("**/memory/*$", false, CounterIds, CounterOf)
--]=]

export type Node = {
	Name: string,
	Parent: number,
	FirstChild: number,
	Level: number,
}

type Path = {
	Segments: { string },
	RequireRoot: boolean,
	RequireLeaf: boolean,
	Fixed: number,
}

local LONGEST_MASK = 4095
local STAR = string.byte("*")
local ONE = string.byte("?")
local ONE_TOO = string.byte("#")
local SLASH = string.byte("/")
local BACKSLASH = string.byte("\\")
local DOLLAR = string.byte("$")
local ANY = "*"
local ANY_DEPTH = "**"
local PAST_MASK = -1

local SAME = buffer.create(256)
for Byte = 0, 255 do
	buffer.writeu8(SAME, Byte, Byte)
end
local FOLDED = buffer.fromstring(string.lower(buffer.tostring(SAME)))

local Masks = {}

@native
local function Matches(Name: string, Mask: string, Fold: buffer): boolean
	local NameLength, MaskLength = string.len(Name), string.len(Mask)
	local At, MaskAt = 1, 1
	local StarAt, ResumeAt = 0, 0
	while At <= NameLength do
		local Wanted = if MaskAt <= MaskLength then string.byte(Mask, MaskAt) else PAST_MASK
		if Wanted == buffer.readu8(Fold, (string.byte(Name, At))) or Wanted == ONE or Wanted == ONE_TOO then
			At += 1
			MaskAt += 1
		elseif Wanted == STAR then
			StarAt = MaskAt
			MaskAt += 1
			ResumeAt = At
		elseif StarAt > 0 then
			MaskAt = StarAt + 1
			ResumeAt += 1
			At = ResumeAt
		else
			return false
		end
	end

	while MaskAt <= MaskLength and string.byte(Mask, MaskAt) == STAR do
		MaskAt += 1
	end
	return MaskAt > MaskLength
end

local function SegmentMatches(Name: string, Segment: string, Fold: buffer): boolean
	return Segment == ANY or Segment == ANY_DEPTH or Matches(Name, Segment, Fold)
end

local function IsUsable(Mask: string): boolean
	return Mask ~= "" and #Mask <= LONGEST_MASK
end

function Masks.FindNamed(
	Mask: string,
	CaseSensitive: boolean,
	Ids: { number },
	NameOf: (Id: number) -> string?
): { number }
	local Found: { number } = {}
	if not IsUsable(Mask) then
		return Found
	end

	local Names = table.create(#Ids) :: { string | false }
	for Index, Id in Ids do
		Names[Index] = NameOf(Id) or false
	end

	local Fold = if CaseSensitive then SAME else FOLDED
	local Alternatives = string.split(if CaseSensitive then Mask else string.lower(Mask), "|")
	if Alternatives[#Alternatives] == "" then
		table.remove(Alternatives)
	end
	for _, Alternative in Alternatives do
		for Index, Id in Ids do
			local Name = Names[Index]
			if Name and Matches(Name, Alternative, Fold) then
				table.insert(Found, Id)
			end
		end
	end
	return Found
end

local function ParsePath(Text: string): Path
	local First = string.byte(Text, 1)
	local RequireRoot = First == SLASH or First == BACKSLASH
	local Parts = string.split(string.gsub(if RequireRoot then string.sub(Text, 2) else Text, "\\", "/"), "/")

	local Last = Parts[#Parts]
	local RequireLeaf = string.byte(Last, -1) == DOLLAR
	if RequireLeaf then
		Parts[#Parts] = if Last == "$" then ANY else string.sub(Last, 1, -2)
	end

	local Segments: { string } = {}
	local Fixed = 0
	for _, Part in Parts do
		if Part ~= "" then
			table.insert(Segments, Part)
			Fixed += if Part == ANY_DEPTH then 0 else 1
		end
	end
	return { Segments = Segments, RequireRoot = RequireRoot, RequireLeaf = RequireLeaf, Fixed = Fixed }
end

local function PathMatches(
	Path: Path,
	Counter: Node,
	CounterOf: (Id: number) -> Node?,
	Fold: buffer,
	Most: number
): boolean
	local Segments = Path.Segments
	local Count = #Segments
	if Path.RequireLeaf and Counter.FirstChild > 0 then
		return false
	end
	if Counter.Level + 1 < Path.Fixed then
		return false
	end

	local Leaf = Segments[Count]
	if Leaf ~= ANY_DEPTH and not SegmentMatches(Counter.Name, Leaf, Fold) then
		return false
	end

	local Parent = Counter.Parent
	local Index = if Leaf == ANY_DEPTH then Count else Count - 1
	while Index >= 1 do
		local Segment = Segments[Index]
		if Segment == ANY_DEPTH and Index == 1 then
			Index = 0
		elseif Segment == ANY_DEPTH then
			local Target = Segments[Index - 1]
			local Found = false
			local Visited = 0
			while Parent > 0 and Visited < Most do
				Visited += 1
				local Ancestor = CounterOf(Parent)
				if not Ancestor then
					break
				end
				Parent = Ancestor.Parent
				if SegmentMatches(Ancestor.Name, Target, Fold) then
					Found = true
					break
				end
			end
			if not Found then
				return false
			end
			Index -= 2
		else
			local Ancestor = if Parent > 0 then CounterOf(Parent) else nil
			if not Ancestor or not SegmentMatches(Ancestor.Name, Segment, Fold) then
				return false
			end
			Parent = Ancestor.Parent
			Index -= 1
		end
	end

	local IsAnywhere = (Count == 1 and not Path.RequireRoot) or Segments[1] == ANY_DEPTH
	return IsAnywhere or Parent == 0
end

function Masks.FindCounters(
	Mask: string,
	CaseSensitive: boolean,
	Ids: { number },
	CounterOf: (Id: number) -> Node?
): { number }
	local Found: { number } = {}
	if not IsUsable(Mask) then
		return Found
	end

	local Fold = if CaseSensitive then SAME else FOLDED
	for _, Alternative in string.split(if CaseSensitive then Mask else string.lower(Mask), "|") do
		local Path = ParsePath(Alternative)
		if #Path.Segments == 0 then
			continue
		end
		for _, Id in Ids do
			local Counter = CounterOf(Id)
			if Counter and PathMatches(Path, Counter, CounterOf, Fold, #Ids) then
				table.insert(Found, Id)
			end
		end
	end
	return Found
end

return Masks
