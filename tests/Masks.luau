--[=[
	Masks tests: LibMP's matching quirks on hand-made names and a hand-made counter tree, for the cases the
	captures' names never reach. A literal tried before a star, ? and # each one character, duplicates kept
	across alternatives, masks too long to use, ** binding the nearest match without backtracking, root
	anchoring, and leaves

	Run from the project root: zune run tests/Masks.luau
--]=]

local Masks = require("../src/Masks")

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

local NAMES = { "ab", "*xb", "Sleep", "", "a|b" }
local IDS = { 1, 2, 3, 4, 5 }

local TREE: { [number]: Masks.Node } = {
	[1] = { Name = "a", Parent = 0, FirstChild = 2, Level = 0 },
	[2] = { Name = "x", Parent = 1, FirstChild = 3, Level = 1 },
	[3] = { Name = "x", Parent = 2, FirstChild = 4, Level = 2 },
	[4] = { Name = "q", Parent = 3, FirstChild = 5, Level = 3 },
	[5] = { Name = "y", Parent = 4, FirstChild = 0, Level = 4 },
	[6] = { Name = "Y", Parent = 0, FirstChild = 0, Level = 0 },
}
local TREE_IDS = { 1, 2, 3, 4, 5, 6 }

local function Named(Mask: string, CaseSensitive: boolean?): string
	local Found = Masks.FindNamed(Mask, CaseSensitive == true, IDS, function(Id: number): string?
		return NAMES[Id]
	end)
	return table.concat(Found, ",")
end

local function Counters(Mask: string, CaseSensitive: boolean?): string
	local Found = Masks.FindCounters(Mask, CaseSensitive == true, TREE_IDS, function(Id: number): Masks.Node?
		return TREE[Id]
	end)
	return table.concat(Found, ",")
end

local function CheckNamed()
	local Cases = {
		{ "*b", "1,5" },
		{ "?b", "1" },
		{ "#b", "1" },
		{ "S*p", "3" },
		{ "sleep", "3" },
		{ "ab|a*", "1,1,5" },
		{ "ab|", "1" },
		{ "|ab", "4,1" },
		{ "", "" },
		{ "*", "1,3,4,5" },
		{ string.rep("*", 4095), "1,2,3,4,5" },
		{ string.rep("*", 4096), "" },
	}
	for _, Case in Cases do
		local Got = Named(Case[1])
		Check(`name mask "{string.sub(Case[1], 1, 12)}"`, Got == Case[2], Got)
	end
	Check("case sensitive misses", Named("sleep", true) == "", Named("sleep", true))
	Check("case sensitive hits", Named("Sleep", true) == "3")
end

local function CheckCounters()
	local Cases: { { string | boolean } } = {
		{ "a/x/**/y", "" },
		{ "**/y", "5,6" },
		{ "**/y", "5", true },
		{ "a/**", "2,3,4,5" },
		{ "/a", "1" },
		{ "x", "2,3" },
		{ "a/x", "2" },
		{ "a\\x", "2" },
		{ "/a//x/", "2" },
		{ "a/x/x$", "" },
		{ "**/q/$", "5" },
		{ "**/x/**", "3,4,5" },
		{ "**/x/**|**/q/**", "3,4,5,5" },
		{ "**/x/**|", "3,4,5" },
		{ "$", "5,6" },
		{ "/*", "1,6" },
		{ "x/q", "" },
	}
	for _, Case in Cases do
		local Got = Counters(Case[1] :: string, Case[3] :: boolean?)
		Check(`counter mask "{Case[1]}"{if Case[3] then " case sensitive" else ""}`, Got == Case[2], Got)
	end
end

CheckNamed()
CheckCounters()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
