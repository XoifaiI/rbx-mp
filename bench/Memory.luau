--[=[
	Memory benchmark: what stays alive after opening the fixture capture, after reading all 64 frame descriptors,
	and while a timeline of every frame is held, with scopes only and with labels and events, measured with a full
	collection before each reading. Also what one walk allocates, which is what a caller pays each time it asks again,
	and what is left once it is dropped, which should be nothing

	Run from the project root: zune run bench/Memory.luau
--]=]

local MicroProfile = require("../src")

local Data = zune.fs.readFile("tests/fixtures/capture.gprx", true) :: buffer
local Collect = zune.luau.garbagecollect

local function LiveKilobytes(): number
	Collect()
	return gcinfo()
end

local Baseline = LiveKilobytes()
local Profile = assert(MicroProfile.Open(Data))
local Opened = LiveKilobytes()

for Id = Profile.FirstFrame, Profile.LastFrame do
	assert(Profile:Frame(Id))
end
local FramesRead = LiveKilobytes()

local function Walk(Chosen: MicroProfile.Filter?): string
	local Found = assert(Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, Chosen))
	return `{Found.ScopeCount} scopes, {Found.LabelCount} labels, {Found.EventCount} events`
end

local function Report(Name: string, Chosen: MicroProfile.Filter?)
	local Before = LiveKilobytes()
	local Counts = Walk(Chosen)
	local Start = gcinfo()
	Walk(Chosen)
	local Allocated = gcinfo() - Start
	local Left = LiveKilobytes() - Before
	print(string.format("%-22s %s, %d KB allocated a walk, %d KB left after", Name, Counts, Allocated, Left))
end

local function Kept(Name: string, Chosen: MicroProfile.Filter?)
	local Before = LiveKilobytes()
	local Found = assert(Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, Chosen))
	local Size = buffer.len(Found.Scopes) + buffer.len(Found.Labels) + buffer.len(Found.Events)
	print(
		string.format(
			"%-22s %d KB kept while held, %d KB of it record buffers",
			Name,
			LiveKilobytes() - Before,
			Size // 1024
		)
	)
end

print(string.format("open                   %d KB", Opened - Baseline))
print(string.format("64 frame descriptors   %d KB", FramesRead - Opened))
Kept("scopes only", nil)
Kept("with labels and events", { WithLabels = true, WithEvents = true })
Report("scopes only", nil)
Report("with labels and events", { WithLabels = true, WithEvents = true })
