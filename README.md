# MicroProfile

A native Luau version of [LibMP](https://github.com/Roblox/libmp), Roblox's MicroProfiler library, with no
WebAssembly. It reads MicroProfiler captures inside Roblox and gives the same answers as LibMP's read API.

## What it does

- Opens a capture in any container form: raw `.gprx`, LZ4, Base64, or a `.x.html` dump
- Frames, timers, threads, groups and counters, by id or by LibMP's name masks
- The timeline of a range of frames as flat buffers of scopes, labels and events, with LibMP's filters
- Counter samples, label text, the platform info, and the place id and UTC samples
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

## License

MIT, see [LICENSE](LICENSE).
