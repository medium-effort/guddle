#!/usr/bin/env python3
"""Tests random programs for hours, for example at night: python scripts/test_random.py [--hours 8] [--seed n]

Every group is compiled several times, run, and compared with Microsoft's compiler (tests/win64/test_optimizer.py), and
in between come divisions and #if conditions. Only failures are kept: results/random/<test>_<seed>/ has the output and
the command that repeats it. Ctrl+C stops it. It runs with low priority, one test at a time.
"""
import argparse
import datetime
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
TESTS, RESULTS = ROOT / "tests" / "win64", ROOT / "results" / "random"
PROGRAMS = 40  # in one group
MOST_FAILURES = 20


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--hours", type=float, default=8)
    p.add_argument("--seed", type=int, default=int(time.time()) % 100_000_000)
    a = p.parse_args()
    end, seed, groups, failures = time.time() + a.hours * 3600, a.seed, 0, 0
    print(f"until {datetime.datetime.fromtimestamp(end):%H:%M}, first seed {seed}", flush=True)
    try:
        while time.time() < end and failures < MOST_FAILURES:
            jobs = [("test_optimizer", [seed, PROGRAMS])]
            if groups % 5 == 0:
                jobs += [("test_division", [seed % 1_000_000]), ("test_conditions", [seed % 1_000_000])]
            for name, args in jobs:
                command = [sys.executable, str(TESTS / f"{name}.py"), *map(str, args)]
                try:
                    r = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, errors="replace", timeout=400,
                                       creationflags=subprocess.BELOW_NORMAL_PRIORITY_CLASS)
                    code, out = r.returncode, r.stdout + r.stderr
                except subprocess.TimeoutExpired:
                    code, out = "timeout", "did not finish in 400 s"
                if code == 0:
                    continue
                failures += 1
                folder = RESULTS / f"{name}_{seed}"
                folder.mkdir(parents=True, exist_ok=True)
                (folder / "output.txt").write_text(f"exit: {code}\nrepeat: {' '.join(command)}\n\n{out}", encoding="utf-8")
                print(f"{datetime.datetime.now():%H:%M} FAIL {name} {seed}: {out.strip().splitlines()[-1][:150] if out.strip() else code}", flush=True)
            groups += 1
            seed += PROGRAMS
    except KeyboardInterrupt:
        print("stopped")
    print(f"{groups * PROGRAMS} random programs, {failures} failures" + (f", see {RESULTS}" if failures else ""))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
