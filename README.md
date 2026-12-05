# MicroProfile

A native Luau version of [LibMP](https://github.com/Roblox/libmp), Roblox's MicroProfiler library, with no
WebAssembly. It reads MicroProfiler captures inside Roblox and gives the same answers as LibMP's read API.

## What it does

- Opens a capture in any container form: raw `.gprx`, LZ4, Base64, or a `.x.html` dump
- Frames, timers, threads, groups and counters, by id or by LibMP's name masks, all matches or the first
- The timeline of a range of frames as flat buffers of scopes, labels and events, with LibMP's filters
- LibMP's log iterator, one entry a step with its thread stacks and scope labels, and its counter iterator
- The tracks and segments of a streamed capture; every other answer comes from the segment selected
- Counter samples, the last sample, the sample at a frame, label text, the platform info, and the place id
  and UTC samples
- Drives the live profiler through `MicroProfilerService` (`MicroProfile.Control`)

## Example

```luau
local MicroProfile = require(path.to.MicroProfile)

local Profile = assert(MicroProfile.Open(assert(MicroProfile.Control.Capture())))
local Found = assert(Profile:Timeline(Profile.FirstFrame, Profile.LastFrame, { SkipGpu = true }))
local Layout = MicroProfile.ScopeLayout

for Index = 0, Found.ScopeCount - 1 do
	local At = Index * Layout.Size
	local Timer = Profile:Timer(buffer.readu32(Found.Scopes, At + Layout.Timer))
	print(Timer and Timer.Name, buffer.readf64(Found.Scopes, At + Layout.Duration))
end
```

Stepping a streamed capture segment by segment, keeping each thread's open scopes across the boundary:

```luau
local Steps = Profile:LogIterator({ TrackScopeLabels = true })
for Segment = 1, #Profile.Tracks[1].Segments do
	if Profile:SelectSegment(Segment) then
		Steps:RewindTo(Profile.FirstFrame, Profile.LastFrame)
		while Steps:Step() do
			local State = Steps.State
			if State.IsEnter then
				print(State.ThreadId, State.TimerId, State.Timestamp)
			end
		end
	end
end
```

## Where it differs from LibMP

- Positions count from 1: tracks, segments, entries and labels. Stack and counter levels count from 0
- An id or field that is not there is `nil`, where LibMP gives 0
- Selecting a segment with no frames, such as one still being recorded, fails and keeps the selection;
  LibMP selects it and then answers nothing
- An iterator takes its config when made, under LibMP's field names; a new config needs a new iterator
- With `SkipGpuThreads` the GPU thread is skipped even when it is the only thread
- A sample at a frame where every sample has the same frame id gives that sample, where LibMP divides by 0

## License

MIT, see [LICENSE](LICENSE).
