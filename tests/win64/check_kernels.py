"""Looks for a mistake of ptxas in the machine code of the kernels: python tests/win64/check_kernels.py [file.exe or .obj]

Threads of a warp that took different paths wait for each other with the registers B0-B15. When a function needs too many
of them, ptxas (CUDA 12.8) borrows one: save Bk, load another set of threads, wait, put the old set back. The register
belongs to the whole warp, so other threads may have changed it in between. Then threads can pass a barrier without the
rest of their warp, and the kernel hangs or stops with "illegal instruction", depending on the timing.

The remedy is to split the function (__noinline__). B0 is not reported: ptxas uses it around every call.
"""
import os
import pathlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]


def cuobjdump():
    places = [os.environ.get("CUDA_PATH", "")] + sorted(map(str, pathlib.Path("C:/Program Files/NVIDIA GPU Computing Toolkit/CUDA").glob("v*")), reverse=True)
    found = [p for p in (pathlib.Path(folder) / "bin" / "cuobjdump.exe" for folder in places if folder) if p.exists()]
    return shutil.which("cuobjdump") or (str(found[0]) if found else sys.exit("FAIL cuobjdump not found: it is part of the CUDA Toolkit"))


def kernels(text):
    name, code = None, []
    for line in text:
        found = re.search(r"Function : (\S+)", line)
        if found:
            if code:
                yield name, code
            name, code = found[1], []
        found = re.match(r"\s+/\*([0-9a-f]{4,5})\*/\s+(.*?)\s*;", line)
        if found and found[2] != "NOP":
            code.append((found[1], found[2]))
    if code:
        yield name, code


def borrowed(code):
    for (at, first), (_, second), (_, third) in zip(code, code[1:], code[2:]):
        found = re.match(r"BMOV\.32 (B[1-9]\d*), R\d+", first)
        if found and second == f"BSYNC {found[1]}" and re.match(rf"BMOV\.32 {found[1]}, R\d+", third):
            yield at, found[1]


def main():
    file = sys.argv[1] if len(sys.argv) > 1 else str(ROOT / "build" / "gpu2exe.exe")
    run = subprocess.Popen([cuobjdump(), "-sass", file], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace")
    count = bad = 0
    for name, code in kernels(run.stdout):
        count += 1
        places = list(borrowed(code))
        if places:
            bad += 1
            print(f"FAIL {name[:110]}: {len(places)} places, first at 0x{places[0][0]} ({places[0][1]})")
    if run.wait() or not count:
        print("FAIL cuobjdump could not read", file)
        return 1
    print(f"{count} functions, {bad} with borrowed registers")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
