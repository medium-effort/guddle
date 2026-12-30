#!/usr/bin/env python3
"""Measures how long it takes to turn C source files into a Windows program, linking included.

    python scripts/bench_windows.py --lua lua-5.4.7 --sqlite sqlite-amalgamation-3470200 \
                                    --mbedtls mbedtls-2.28.9 [--tcc tcc.exe]

Compares gpu2exe with Microsoft's compiler (cl), which uses all processor cores (/MP), and with
TinyCC if --tcc is given. Every compiler gets the same source files and settings. Compilers take
turns, so background activity affects all of them. The tables show the median of all runs.
"""
import argparse
import glob
import os
import pathlib
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

import toolchain_paths

ROOT = pathlib.Path(__file__).resolve().parents[1]
GPU2EXE = toolchain_paths.exe_path(ROOT / "build")
HELLO = '#include <stdio.h>\nint main(void) { printf("Hello, world!\\n"); return 0; }\n'
MBED_CONFIG = "#undef MBEDTLS_HAVE_ASM\n#undef MBEDTLS_AESNI_C\n#undef MBEDTLS_PADLOCK_C\n"
MBED_MAIN = """#include <stdio.h>
#include "mbedtls/ecp.h"
#include "mbedtls/rsa.h"
#include "mbedtls/sha256.h"
int main(void) { int i, r = 0; for (i = 0; i < 5; i++) r |= mbedtls_ecp_self_test(0) | mbedtls_rsa_self_test(0) | mbedtls_sha256_self_test(0); printf("%d\\n", r); return r; }
"""
LUA_PROGRAM = """local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
local t = {} for i = 1, 300000 do t[i] = (i * 7919) % 300007 end table.sort(t)
print(fib(30), t[1], t[#t])"""
SQL_PROGRAM = """create table t(a integer primary key, b int, c text);
with recursive n(i) as (select 1 union all select i + 1 from n where i < 150000) insert into t select i, i * 7919 % 100003, 'row ' || i from n;
create index x on t(b);
select count(*), sum(b), max(c) from t where b between 1000 and 90000;
select b % 10, count(*), avg(length(c)) from t group by 1 order by 1;"""


def msvc_environment():
    vswhere = pathlib.Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True, check=True).stdout.strip()
    out = subprocess.run(f'cmd /c ""{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set"', capture_output=True, text=True).stdout
    return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)


def timed(cmd, cwd, env=None, **kw):
    t = time.perf_counter()
    r = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, **kw)
    return time.perf_counter() - t, r


def background(tmp, projects, command, runs):
    """Compiles with the background process: everything as before, after a change to the last source file, and after a
    change to every source file. Then nothing can be skipped, so that is also compared with a full build by cl /Od."""
    subprocess.run([GPU2EXE, "--server-start"], stdout=subprocess.DEVNULL, check=True)
    try:
        print("| Project | Nothing changed | One file changed |\n|---|---:|---:|", flush=True)
        for k, (name, src, defs, incs, libs, _, _) in enumerate(projects):
            changed = tmp / f"changed{k}{os.path.basename(src[-1])}"  # a copy: the original stays as it is
            text = pathlib.Path(src[-1]).read_bytes()
            changed.write_bytes(text)
            _, cmd, _ = command("gpu2exe", name, [*src[:-1], str(changed)], defs, [*incs, os.path.dirname(src[-1])], libs)
            row = []
            for change in (False, True):
                times = []
                for i in range(runs + 1):
                    if change:
                        changed.write_bytes(text + b"\nstatic int bench_%d;\n" % i)
                    sec, r = timed(cmd, tmp)
                    if r.returncode != 0:
                        sys.exit(f"{name} failed: {r.stdout}{r.stderr}")
                    if i > 0:
                        times.append(sec)
                row.append(times)
            print(f"| {name} | " + " | ".join(f"{statistics.median(t):.2f} s" for t in row) + " |", flush=True)
            print("  fastest to slowest: " + ", ".join(f"{min(t):.2f}-{max(t):.2f} s" for t in row), file=sys.stderr)

        print("\n| Every file changed | gpu2exe | cl /Od |\n|---|---:|---:|", flush=True)
        for k, (name, src, defs, incs, libs, _, _) in enumerate(projects):
            folder = tmp / f"all{k}"
            folder.mkdir()
            texts = {folder / os.path.basename(f): pathlib.Path(f).read_bytes() for f in src}
            times = {"gpu2exe": [], "cl /Od": []}
            for i in range(runs + 1):
                for c in times:
                    for f, text in texts.items():
                        f.write_bytes(text + b"\nstatic int bench_%d_%d;\n" % (i, len(c)))
                    exe, cmd, env = command(c, name, [str(f) for f in texts], defs, [*incs, os.path.dirname(src[0])], libs)
                    pathlib.Path(exe).unlink(missing_ok=True)
                    sec, r = timed(cmd, tmp, env)
                    if r.returncode != 0 or not os.path.exists(exe):
                        sys.exit(f"{name}, {c} failed: {r.stdout}{r.stderr}")
                    if i > 0:
                        times[c].append(sec)
            print(f"| {name} | " + " | ".join(f"{statistics.median(t):.2f} s" for t in times.values()) + " |", flush=True)
            print("  fastest to slowest: " + ", ".join(f"{c} {min(t):.2f}-{max(t):.2f} s" for c, t in times.items()), file=sys.stderr)
    finally:
        subprocess.run([GPU2EXE, "--server-stop"], stdout=subprocess.DEVNULL)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lua"), ap.add_argument("--sqlite"), ap.add_argument("--mbedtls"), ap.add_argument("--tcc")
    ap.add_argument("--runs", type=int, default=9)
    ap.add_argument("--slow-runs", type=int, default=3, help="runs of cl /O2")
    ap.add_argument("--only", help="comma-separated names to measure, such as hello,lua")
    ap.add_argument("--background", action="store_true", help="only measure gpu2exe with its background process")
    args = ap.parse_args()
    env = msvc_environment()
    cl = shutil.which("cl", path=env["Path"] if "Path" in env else env["PATH"])

    with tempfile.TemporaryDirectory(prefix="gpu2exe_bench_") as t:
        tmp = pathlib.Path(t)
        (tmp / "hello.c").write_text(HELLO)
        projects = [("Hello world", [str(tmp / "hello.c")], [], [], [], [], None)]
        if args.lua:
            src = [f for f in sorted(glob.glob(os.path.join(os.path.abspath(args.lua), "src", "*.c"))) if not f.endswith("luac.c")]
            (tmp / "p.lua").write_text(LUA_PROGRAM)
            projects.append(("Lua 5.4.7", src, ["LUA_USE_JUMPTABLE=0"], [], [], ["p.lua"], None))
        if args.mbedtls:
            root = os.path.abspath(args.mbedtls)
            (tmp / "mbed_config.h").write_text(MBED_CONFIG)
            (tmp / "mbed_main.c").write_text(MBED_MAIN)
            projects.append(("mbedTLS 2.28.9", sorted(glob.glob(os.path.join(root, "library", "*.c"))) + [str(tmp / "mbed_main.c")],
                             ['MBEDTLS_USER_CONFIG_FILE="mbed_config.h"', "MBEDTLS_NO_UDBL_DIVISION"],
                             [os.path.join(root, "include"), str(tmp)], ["ws2_32", "advapi32", "bcrypt"], [], None))
        if args.sqlite:
            root = os.path.abspath(args.sqlite)
            projects.append(("SQLite 3.47.2", [os.path.join(root, f) for f in ("sqlite3.c", "shell.c")],
                             ["SQLITE_THREADSAFE=0", "SQLITE_OMIT_LOAD_EXTENSION"], [root], [], [":memory:"], SQL_PROGRAM))

        if args.only:
            wanted = args.only.lower().split(",")
            projects = [p for p in projects if p[0].split()[0].lower() in wanted]

        def command(compiler, name, src, defs, incs, libs):
            exe = str(tmp / f"{name.split()[0]}_{compiler.replace(' ', '').replace('/', '')}.exe")
            if compiler.startswith("cl"):
                obj = tmp / "obj"
                obj.mkdir(exist_ok=True)
                return exe, [cl, "/nologo", "/w", compiler.split()[1], *(["/MP"] if len(src) > 1 else []), *(f"/D{d}" for d in defs),
                             *(f"/I{i}" for i in incs), *src, f"/Fe{exe}", f"/Fo{obj}\\", "/link", *(f"{l}.lib" for l in libs)], env
            cc = str(GPU2EXE) if compiler == "gpu2exe" else os.path.abspath(args.tcc)
            return exe, [cc, *(f"-D{d}" for d in defs), *(f"-I{i}" for i in incs), *src, *(f"-l{l}" for l in libs), "-o", exe], None

        if args.background:
            background(tmp, projects, command, args.runs)
            return

        compilers = ["gpu2exe", "cl /Od", "cl /O2"] + (["TinyCC"] if args.tcc else [])
        print("| Project | Files | Lines | " + " | ".join(compilers) + " |\n|---|---:|---:|" + "---:|" * len(compilers), flush=True)
        speed, details = [], []
        for name, src, defs, incs, libs, run_args, stdin in projects:
            times, exes, failed = {c: [] for c in compilers}, {}, {}
            for i in range(args.runs + 1):
                for c in compilers:
                    if c in failed or (c == "cl /O2" and not 0 < i <= args.slow_runs):
                        continue
                    exe, cmd, e = command(c, name, src, defs, incs, libs)
                    sec, r = timed(cmd, tmp, e)
                    if r.returncode != 0:
                        failed[c] = (r.stdout + r.stderr).strip().splitlines()[:3]
                    elif i > 0:  # the first run only fills the disk cache
                        times[c].append(sec)
                        exes[c] = exe
            lines = sum(open(f, "rb").read().count(b"\n") for f in src)
            cell = lambda c: "does not build" if c in failed else f"{statistics.median(times[c]):.2f} s"
            print(f"| {name} | {len(src)} | {lines:,} | " + " | ".join(map(cell, compilers)) + " |", flush=True)
            for c, why in failed.items():
                details.append(f"{name}, {c} failed: {why}")
            exe, cmd, e = command("gpu2exe", name, src, defs, incs, libs)
            prof = [timed(cmd + ["--profile"], tmp, e)[1].stdout for _ in range(args.runs)]
            num = lambda pat: statistics.median(float(re.search(pat, p).group(1)) for p in prof)
            details.append(f"{name}: GPU {num(r'GPU_Total=([0-9.]+)'):.0f} ms, link.exe {num(r'link.exe.: ([0-9.]+)'):.0f} ms; "
                           "fastest to slowest run: " + ", ".join(f"{c} {min(v):.2f}-{max(v):.2f} s" for c, v in times.items() if v))
            if len(src) > 1:
                outputs, runs = set(), {c: [] for c in exes}
                for i in range(args.runs + 1):  # taking turns, so that a short disturbance cannot spoil one compiler's result
                    for c, x in exes.items():
                        sec, r = timed([x, *run_args], tmp, input=stdin)
                        outputs.add((r.returncode, r.stdout))
                        if i > 0:  # Windows checks a new program when it first runs
                            runs[c].append(sec)
                row = {c: statistics.median(t) for c, t in runs.items()}
                details.append(f"running {name}, fastest to slowest: " + ", ".join(f"{c} {min(t):.3f}-{max(t):.3f} s" for c, t in runs.items()))
                speed.append(f"| {name} | " + " | ".join(f"{row[c]:.3f} s" if c in row else "-" for c in compilers) + f" | {'yes' if len(outputs) == 1 else 'NO'} |")
        print("\nHow fast the resulting programs run:\n\n| Program | " + " | ".join(compilers) + " | Same output |\n|---|" + "---:|" * len(compilers) + "---|")
        print("\n".join(speed) + "\n\n" + "\n".join(f"- {d}" for d in details))


if __name__ == "__main__":
    main()
