--[=[
	Timeline benchmark: opening the fixture capture, and walking 1, 8, 32 and all 64 of its frames, given as
	the time per log entry walked. Each round opens a fresh profile, so descriptor reads are counted, and the
	minimum of the rounds is kept. The last line walks every frame with the GPU thread filtered out

	Run from the project root: zune run bench/Timeline.luau
--]=]

local MicroProfile = require("../src")

local ROUNDS = 40

local Data = zune.fs.readFile("tests/fixtures/capture.gprx", true) :: buffer

local function EntriesIn(Profile: MicroProfile.Profile, First: number, Last: number): number
	local Total = 0
	for Id = First, Last do
		local Logs = Profile:ThreadLogs(Id)
		assert(Logs)
		for _, Log in Logs do
			if not Log.IsRemoved then
				Total += Log.EntryCount
			end
		end
	end
	return Total
end

local function Best(Run: () -> ()): number
	local Fastest = math.huge
	for _ = 1, ROUNDS do
		local Started = os.clock()
		Run()
		Fastest = math.min(Fastest, os.clock() - Started)
	end
	return Fastest
end

local Probe = assert(MicroProfile.Open(Data))

local OpenTime = Best(function()
	assert(MicroProfile.Open(Data))
end)
print(string.format("open                %8.1f us", OpenTime * 1e6))

for _, FrameCount in { 1, 8, 32, 64 } do
	local First = Probe.FirstFrame
	local Last = First + FrameCount - 1
	local Entries = EntriesIn(Probe, First, Last)

	local Cold = Best(function()
		local Profile = assert(MicroProfile.Open(Data))
		assert(Profile:Timeline(First, Last))
	end) - OpenTime

	local Warm = Best(function()
		assert(Probe:Timeline(First, Last))
	end)

	print(
		string.format(
			"%2d frames %6d entries  cold %8.1f us (%5.1f ns/entry)  warm %8.1f us (%5.1f ns/entry)",
			FrameCount,
			Entries,
			Cold * 1e6,
			Cold / Entries * 1e9,
			Warm * 1e6,
			Warm / Entries * 1e9
		)
	)
end

local Filtered = Best(function()
	assert(Probe:Timeline(Probe.FirstFrame, Probe.LastFrame, { SkipGpu = true }))
end)
print(string.format("64 frames without the GPU thread  warm %8.1f us", Filtered * 1e6))
