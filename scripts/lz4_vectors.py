"""Writes LZ4 frame test vectors with the reference lz4 library: tests/fixtures/lz4/<name>.lz4 and <name>.bin.

Run from the project root, with the lz4 package installed: python scripts/lz4_vectors.py
"""

import os
import random

import lz4.frame as frame

FOLDER = os.path.join("tests", "fixtures", "lz4")


def text(size, seed):
    words = [b"Heartbeat", b"TS::JobStep", b"Script_", b"Render", b"\x00\x00\x00\x00", b"frame", b"::Commit"]
    rng = random.Random(seed)
    out = bytearray()
    while len(out) < size:
        out += rng.choice(words)
        out += bytes([rng.randrange(256)]) if rng.random() < 0.2 else b" "
    return bytes(out[:size])


def noise(size, seed):
    return random.Random(seed).randbytes(size)


def runs(size):
    out = bytearray()
    pattern = 1
    while len(out) < size:
        out += bytes([pattern & 255]) * (pattern % 70 + 1)
        out += bytes(range(pattern % 7 + 2)) * 9
        pattern += 1
    return bytes(out[:size])


CASES = {
    "empty": (b"", {}),
    "one_byte": (b"x", {}),
    "short_text": (text(40, 1), {}),
    "linked_text": (text(140_000, 2), {"block_linked": True, "block_size": frame.BLOCKSIZE_MAX64KB}),
    "independent_text": (text(140_000, 3), {"block_linked": False, "block_size": frame.BLOCKSIZE_MAX64KB}),
    "linked_256k": (text(300_000, 4), {"block_linked": True, "block_size": frame.BLOCKSIZE_MAX256KB}),
    "noise": (noise(70_000, 5), {"block_size": frame.BLOCKSIZE_MAX64KB}),
    "runs": (runs(140_000), {"block_linked": True}),
    "checksums": (text(140_000, 6), {"block_checksum": True, "content_checksum": True, "store_size": True}),
    "high_compression": (text(140_000, 7), {"compression_level": 12, "block_linked": True}),
}

os.makedirs(FOLDER, exist_ok=True)
for name, (data, options) in CASES.items():
    compressed = frame.compress(data, **options)
    with open(os.path.join(FOLDER, name + ".lz4"), "wb") as file:
        file.write(compressed)
    with open(os.path.join(FOLDER, name + ".bin"), "wb") as file:
        file.write(data)
    print(f"{name:18} {len(data):8} -> {len(compressed):8}  FLG {compressed[4]:02X} BD {compressed[5]:02X}")
