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
import struct
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths


def info_archs(file):
    try:
        out = subprocess.run([file, "--info"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    found = re.search(r"built with CUDA \S+ for (\S+)", out)
    if not found or not re.fullmatch(r"sm_\d+(?:/sm_\d+)*", found[1]):
        return None
    return [int(x) for x in re.findall(r"\d+", found[1])]


def cubin_archs(data):
    archs, i = [], data.find(b"\x50\xed\x55\xba")
    while i >= 0:
        version, hsize, size = struct.unpack_from("<HHQ", data, i + 4) if i + 16 <= len(data) else (0, 0, 0)
        end = i + hsize + size
        if version == 1 and hsize == 16 and end <= len(data):
            pos = i + hsize
            while pos < end:
                if pos + 0x20 > end:
                    return None
                kind, _, hdr = struct.unpack_from("<HHI", data, pos)
                padded = struct.unpack_from("<Q", data, pos + 8)[0]
                if kind not in (1, 2) or hdr < 0x20 or hdr > end - pos or padded > end - pos - hdr:
                    return None
                if kind == 2:
                    archs.append(struct.unpack_from("<I", data, pos + 0x1c)[0])
                pos += hdr + padded
            i = data.find(b"\x50\xed\x55\xba", end)
        else:
            i = data.find(b"\x50\xed\x55\xba", i + 1)
    j = data.find(b"\x7fELF")
    while j >= 0:
        if j + 52 <= len(data) and data[j + 4] == 2 and data[j + 5] == 1 and struct.unpack_from("<H", data, j + 18)[0] == 190:
            archs.append((struct.unpack_from("<I", data, j + 48)[0] >> 16) & 0xFF)
        j = data.find(b"\x7fELF", j + 4)
    return archs or None


def info_archs(file):
    try:
        out = subprocess.run([file, "--info"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    found = re.search(r"built with CUDA \S+ for (\S+)", out)
    if not found or not re.fullmatch(r"sm_\d+(?:/sm_\d+)*", found[1]):
        return None
    return [int(x) for x in re.findall(r"\d+", found[1])]


def cubin_archs(data):
    archs, i = [], data.find(b"\x50\xed\x55\xba")
    while i >= 0:
        version, hsize, size = struct.unpack_from("<HHQ", data, i + 4) if i + 16 <= len(data) else (0, 0, 0)
        end = i + hsize + size
        if version == 1 and hsize == 16 and end <= len(data):
            pos = i + hsize
            while pos < end:
                if pos + 0x20 > end:
                    return None
                kind, _, hdr = struct.unpack_from("<HHI", data, pos)
                padded = struct.unpack_from("<Q", data, pos + 8)[0]
                if kind not in (1, 2) or hdr < 0x20 or hdr > end - pos or padded > end - pos - hdr:
                    return None
                if kind == 2:
                    archs.append(struct.unpack_from("<I", data, pos + 0x1c)[0])
                pos += hdr + padded
            i = data.find(b"\x50\xed\x55\xba", end)
        else:
            i = data.find(b"\x50\xed\x55\xba", i + 1)
    j = data.find(b"\x7fELF")
    while j >= 0:
        if j + 52 <= len(data) and data[j + 4] == 2 and data[j + 5] == 1 and struct.unpack_from("<H", data, j + 18)[0] == 190:
            archs.append((struct.unpack_from("<I", data, j + 48)[0] >> 16) & 0xFF)
        j = data.find(b"\x7fELF", j + 4)
    return archs or None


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
    file = sys.argv[1] if len(sys.argv) > 1 else str(toolchain_paths.exe_path(ROOT / "build"))
    default = pathlib.Path(file).resolve() == toolchain_paths.exe_path(ROOT / "build").resolve()
    archs = info_archs(file) if default else None
    if archs is None:
        try:
            archs = cubin_archs(pathlib.Path(file).read_bytes())
        except OSError:
            archs = None
    if archs and all(0 < a < 70 for a in archs):
        print(f"SKIP {file}: cubins are {', '.join(f'sm_{a}' for a in sorted(set(archs)))}; BMOV/BSYNC check applies to sm_70+")
        return 0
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
