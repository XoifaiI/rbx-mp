"""Native code size and spills, on x64 (Windows) and ARM, from luau-compile's stats.

Counts what Roblox compiles natively: every function in a module with --!native, or only the functions marked
@native, which is what luau-compile compiles too. A module with neither runs interpreted on Roblox, so it is
left out here, though luau-compile would compile all of it.

Run from the project root: python scripts/native_stats.py [path to luau-compile]
"""

import json
import os
import subprocess
import sys
import tempfile

COMPILER = sys.argv[1] if len(sys.argv) > 1 else "luau-compile"
TARGETS = ["x64_ms", "a64"]
SOURCES = sorted(os.path.join("src", name) for name in os.listdir("src") if name.endswith(".luau"))


def is_native(source):
    lines = open(source, encoding="utf-8").read().splitlines()
    return "--!native" in lines[:5] or any(line.strip() == "@native" for line in lines)


def stats(target, source):
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "stats.json")
        subprocess.run(
            [COMPILER, "--record-stats=function", f"--stats-file={path}", "--codegennull", "-O2", "-t1",
             f"--target={target}", source],
            check=True, stdout=subprocess.DEVNULL)
        with open(path) as file:
            return next(iter(json.load(file).values()))


for source in SOURCES:
    if not is_native(source):
        continue
    for target in TARGETS:
        found = stats(target, source)
        lower = found["lowerStats"]
        functions = lower["functions"]
        native = sum(f["asmSize"] for f in functions)
        print(f"{source:22} {target:7} bytecode {found['bytecode']:6}  native {native:6}  "
              f"skipped {lower['skippedFunctions']}  regalloc errors {lower['regAllocErrors']}  "
              f"spill slots {lower['maxSpillSlotsUsed']}  spills {lower['spillsToSlot']}/{lower['spillsToRestore']}")
        for function in functions:
            print(f"    {function['name'] or '(main)':24} line {function['line']:4}  asm {function['asmSize']:6} bytes")
