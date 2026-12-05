--[=[
	Decode benchmark: Base64 and LZ4 frames, the two encodings a capture's blocks can use, in MB a second of
	output at a small and a large size. The minimum of the rounds is kept

	Run from the project root: zune run bench/Decode.luau
--]=]

local Base64 = require("../src/Base64")
local LZ4 = require("../src/LZ4")

local ROUNDS = 30

local function Best(Run: () -> ()): number
	local Fastest = math.huge
	for _ = 1, ROUNDS do
		local Started = os.clock()
		Run()
		Fastest = math.min(Fastest, os.clock() - Started)
	end
	return Fastest
end

local function Report(Name: string, Bytes: number, Seconds: number)
	print(string.format("%-28s %9d bytes  %9.1f us  %7.0f MB/s", Name, Bytes, Seconds * 1e6, Bytes / Seconds / 1e6))
end

local function Base64Text(Size: number): buffer
	local Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	local Text = buffer.create(Size)
	for Index = 0, Size - 1 do
		buffer.writeu8(Text, Index, (string.byte(Alphabet, Index * 7 % 64 + 1)))
	end
	return Text
end

for _, Size in { 64 * 1024, 8 * 1024 * 1024 } do
	local Text = Base64Text(Size)
	local Output = buffer.create(Size // 4 * 3)
	local Seconds = Best(function()
		assert(Base64.Decode(Text, 0, Size, Output, 0))
	end)
	Report(`Base64 {Size // 1024} KB of text`, buffer.len(Output), Seconds)
end

for _, Name in { "linked_text", "linked_256k", "runs", "noise" } do
	local Frame = zune.fs.readFile(`tests/fixtures/lz4/{Name}.lz4`, true) :: buffer
	local Size = buffer.len(zune.fs.readFile(`tests/fixtures/lz4/{Name}.bin`, true) :: buffer)
	local Output = buffer.create(Size)
	local Seconds = Best(function()
		assert(LZ4.DecodeFrame(Frame, 0, buffer.len(Frame), Output, 0, Size))
	end)
	Report(`LZ4 {Name}`, Size, Seconds)
end
