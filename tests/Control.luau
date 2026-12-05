--[=[
	Control tests that need no engine: outside Roblox every command says so instead of failing silently, and a
	wrong argument is an error that blames the line that passed it. The commands themselves are checked
	against the engine in Studio

	Run from the project root: zune run tests/Control.luau
--]=]

local Control = require("../src/Control")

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

local function CheckOutsideRoblox()
	local Commands: { [string]: () -> (any, string?) } = {
		EnableProfiler = function()
			return Control.EnableProfiler(true)
		end,
		EnableCapture = function()
			return Control.EnableCapture(false)
		end,
		ShowUI = function()
			return Control.ShowUI(true)
		end,
		SetFrameLimit = function()
			return Control.SetFrameLimit(256)
		end,
		SetMemoryTarget = function()
			return Control.SetMemoryTarget(0)
		end,
		ResetSlot = function()
			return Control.ResetSlot(5)
		end,
		CaptureToSlot = function()
			return Control.CaptureToSlot(5, 0, "Compressed")
		end,
		ReadSlot = function()
			return Control.ReadSlot(0)
		end,
		Capture = function()
			return Control.Capture()
		end,
		CaptureHtml = function()
			return Control.Capture(10, "CompressedHtml")
		end,
	}
	for Name, Command in Commands do
		local Result, Problem = Command()
		Check(`{Name} outside Roblox fails`, not Result)
		Check(
			`{Name} outside Roblox says why`,
			Problem ~= nil and string.find(Problem, "inside Roblox", 1, true) ~= nil,
			Problem
		)
	end
end

local function CheckBadArguments()
	local Calls: { [string]: () -> () } = {
		["EnableProfiler with a string"] = function()
			Control.EnableProfiler("yes" :: any)
		end,
		["ShowUI with nil"] = function()
			Control.ShowUI(nil :: any)
		end,
		["SetFrameLimit below 0"] = function()
			Control.SetFrameLimit(-1)
		end,
		["SetFrameLimit with a fraction"] = function()
			Control.SetFrameLimit(1.5)
		end,
		["SetFrameLimit past i32"] = function()
			Control.SetFrameLimit(2 ^ 31)
		end,
		["SetMemoryTarget with NaN"] = function()
			Control.SetMemoryTarget(0 / 0)
		end,
		["ResetSlot past u32"] = function()
			Control.ResetSlot(2 ^ 32)
		end,
		["CaptureToSlot with an unknown format"] = function()
			Control.CaptureToSlot(5, 0, "Zip" :: any)
		end,
		["CaptureToSlot with infinite frames"] = function()
			Control.CaptureToSlot(5, math.huge, "Raw")
		end,
		["ReadSlot with a string"] = function()
			Control.ReadSlot("0" :: any)
		end,
		["Capture with an unknown format"] = function()
			Control.Capture(0, "raw" :: any)
		end,
		["Capture with negative frames"] = function()
			Control.Capture(-5)
		end,
	}
	for Name, Call in Calls do
		local Ran, Message = pcall(Call)
		Check(`{Name} throws`, not Ran)
		Check(`{Name} blames the caller`, string.find(tostring(Message), "tests", 1, true) ~= nil, tostring(Message))
	end
end

CheckOutsideRoblox()
CheckBadArguments()

print(`{Passes} passed, {Failures} failed`)
if Failures > 0 then
	error(`{Failures} checks failed`, 0)
end
