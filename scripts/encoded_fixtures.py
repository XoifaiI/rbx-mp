"""Writes tests/fixtures/capture.gprx again in the other container forms, the way LibMP's writer does:
LZ4 blocks with trailers (capture.lz4.gprx), Base64 blocks (capture.base64.gprx), a .x.html dump
(capture.x.html) and the comment's body alone (capture.body.txt). The magic banner and empty blocks stay
raw, a fresh index goes last, and old index and terminator blocks are dropped.

Run from the project root, with the lz4 package installed: python scripts/encoded_fixtures.py
"""

import base64
import os
import struct

import lz4.frame

FIXTURES = os.path.join("tests", "fixtures")
GUID = bytes.fromhex("718C507D3ABD436AA31CB7A52BB5E424")
MAGIC = 0x46423041
INDEX, TERMINATOR = 1033, 1031
RAW, BASE64, LZ4, LZ4_BASE64 = 0, 1, 2, 3


def align(value, step):
    return value + (-value) % step


def read_blocks(data):
    blocks = []
    at = 0
    while at + 32 <= len(data):
        meta0, low, high, btype, tmeta, enc, bid, unc, size = struct.unpack_from("<QIIHBBIII", data, at)
        start = at + 32
        if size == 0xFFFFFFFF:
            end = start
            while True:
                end += 512
                if data[end - 16:end] == GUID:
                    actual, distance = struct.unpack_from("<II", data, end - 24)
                    if distance == end - start:
                        break
            size_on_disk, distance = actual, distance
        else:
            size_on_disk = distance = size
        assert enc == RAW and size_on_disk == unc
        if btype not in (INDEX, TERMINATOR):
            blocks.append((meta0, low, high, btype, tmeta, bid, data[start:start + unc]))
        at = align(start + distance, 8)
        if btype in (INDEX, TERMINATOR):
            break
    return blocks


def compress(payload):
    return lz4.frame.compress(
        payload,
        block_size=lz4.frame.BLOCKSIZE_MAX64KB,
        block_linked=True,
        content_checksum=False,
        store_size=False,
    )


def encode(payload, encoding):
    if encoding == BASE64:
        return base64.b64encode(payload)
    if encoding == LZ4:
        return compress(payload)
    return base64.b64encode(compress(payload))


def header(meta0, low, high, btype, tmeta, enc, bid, unc, size, text, first):
    binary = struct.pack("<QIIHBBIII", meta0, low, high, btype, tmeta, enc, bid, unc, size)
    if not text:
        return binary
    hexed = binary.hex().upper().encode()
    return b"<!--A0BF00000000" + hexed[16:] if first else hexed


def trailer(actual, distance, text):
    numbers = struct.pack("<II", actual, distance)
    return numbers.hex().upper().encode() + GUID.hex().upper().encode() if text else numbers + GUID


def write(blocks, encoding, use_trailer, text):
    header_size, trailer_size = (64, 48) if text else (32, 24)
    pad = b"." if text else b"\0"
    out = bytearray()
    entries = bytearray()
    for index, (meta0, low, high, btype, tmeta, bid, payload) in enumerate(blocks):
        first = index == 0
        block_encoding = encoding if payload and not first else RAW
        stored = encode(payload, block_encoding) if block_encoding else payload
        if first and text:
            meta0 = struct.unpack("<Q", b"<!--A0BF")[0]
        elif first:
            meta0 = MAGIC << 32
        start = len(out) + header_size
        entries += struct.pack("<QIIHBBIII", meta0, low, high, btype, tmeta, block_encoding, bid, len(payload), len(stored))
        entries += struct.pack("<Q", start)
        if block_encoding and use_trailer:
            distance = align(len(stored) + trailer_size, 512)
            out += header(meta0, low, high, btype, tmeta, block_encoding, bid, len(payload), 0xFFFFFFFF, text, first)
            out += stored + pad * (distance - len(stored) - trailer_size) + trailer(len(stored), distance, text)
        else:
            out += header(meta0, low, high, btype, tmeta, block_encoding, bid, len(payload), len(stored), text, first)
            out += stored + pad * (align(len(stored), 8) - len(stored))

    index_id = max(block[5] for block in blocks) + 1
    stored = encode(bytes(entries), encoding)
    distance = align(len(stored) + trailer_size, 512)
    out += header(0, 0, 0, INDEX, 0, encoding, index_id, len(entries), 0xFFFFFFFF, text, False)
    out += stored + pad * (distance - len(stored) - trailer_size) + trailer(len(stored), distance, text)
    return bytes(out)


blocks = read_blocks(open(os.path.join(FIXTURES, "capture.gprx"), "rb").read())
html = b'-->\n<!DOCTYPE html>\n<html>\n<script src="./1.1/libmp.js"></script>\n</html>\n'
outputs = {
    "capture.lz4.gprx": write(blocks, LZ4, True, False),
    "capture.base64.gprx": write(blocks, BASE64, False, False),
    "capture.x.html": write(blocks, LZ4_BASE64, True, True) + html,
    "capture.body.txt": write(blocks, LZ4_BASE64, True, True)[4:],
}
for name, data in outputs.items():
    with open(os.path.join(FIXTURES, name), "wb") as file:
        file.write(data)
    print(f"{name:22} {len(data):9} bytes")
