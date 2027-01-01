#!/usr/bin/env python3
"""Runs all tests on build/gpu2exe.exe, several at the same time: python scripts/test_all.py [name...] [--seed n] [--list]

Prints one line per test and the output of those that fail. Exit code 0: everything passed. Tests that need most of the
graphics memory run without other tests on the graphics card next to them.
"""
import argparse
import os
import pathlib
import random
import subprocess
import sys
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
TESTS, SCRIPTS, PROGRAMS = ROOT / "tests" / "win64", ROOT / "scripts", ROOT / "benchmarks" / "programs" / "check.py"
SLOTS = 3  # tests on the graphics card at the same time


def all_tests(seed):
    """Name, how many of the slots it takes (0: does not use the graphics card), command. The longest come first."""
    python = sys.executable
    tests = [
        ("cli", SLOTS, [python, TESTS / "test_cli.py"]),
        ("limits", SLOTS, [python, TESTS / "test_limits.py"]),
        ("kernels", 0, [python, TESTS / "check_kernels.py"]),
        ("cxx", 1, [python, ROOT / "cxx" / "test.py"]),
        ("cxxgoto", 1, [python, ROOT / "cxx" / "test_goto.py"]),
        ("server", 1, [python, TESTS / "test_server.py"]),
        ("language", 1, ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", SCRIPTS / "test_win64.ps1"]),
        ("random", 1, [python, TESTS / "test_optimizer.py", seed, 30]),
        ("values", 1, [python, TESTS / "test_initializers.py", seed, 60]),
        ("division", 1, [python, TESTS / "test_division.py", seed % 1000]),
        ("conditions", 1, [python, TESTS / "test_conditions.py", seed % 1000]),
    ]
    if PROGRAMS.exists():  # not in the repository: real programs with their own tests
        tests[3:3] = [(name, 1, [python, PROGRAMS, name]) for name in ("games", "sqlite", "tcc", "lua", "small")]
    return [(name, slots, list(map(str, command))) for name, slots, command in tests]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("names", nargs="*")
    p.add_argument("--seed", type=int, default=random.randrange(1000, 10_000_000), help="for the random programs")
    p.add_argument("--list", action="store_true")
    a = p.parse_args()
    tests = all_tests(a.seed)
    unknown = set(a.names) - {t[0] for t in tests}
    if unknown or a.list:
        print("tests:", " ".join(t[0] for t in tests))
        return 2 if unknown else 0
    waiting = [t for t in tests if not a.names or t[0] in a.names]
    number, free, failed, start = len(waiting), SLOTS, [], time.time()
    changed = threading.Condition()

    def run(name, slots, command):
        nonlocal free
        begin = time.time()
        try:
            r = subprocess.run(command, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
                               timeout=300, env=dict(os.environ, PYTHONIOENCODING="utf-8"))
            code, out = r.returncode, r.stdout
        except subprocess.TimeoutExpired as e:
            code, out = "timeout", (e.stdout or b"").decode("utf-8", "replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        except OSError as e:
            code, out = "not started", str(e)
        with changed:
            free += slots
            lines = [line for line in out.splitlines() if line.strip()]
            print(f"{'ok  ' if code == 0 else 'FAIL'} {name:<11}{time.time() - begin:4.0f} s  {lines[-1][:140] if lines else ''}", flush=True)
            if code != 0:
                failed.append(name)
                print(f"     exit: {code}\n" + "\n".join("     " + line[:300] for line in lines[-25:]), flush=True)
            changed.notify_all()

    threads = []
    print(f"seed {a.seed}")
    while waiting:
        with changed:
            # In order, so that a test that needs all slots gets its turn.
            ready = next((t for t in waiting if t[1] == 0), None) or (waiting[0] if waiting[0][1] <= free else None)
            if not ready:
                changed.wait()
                continue
            waiting.remove(ready)
            free -= ready[1]
        threads.append(threading.Thread(target=run, args=ready))
        threads[-1].start()
    for t in threads:
        t.join()
    print(f"{number - len(failed)} of {number} passed in {time.time() - start:.0f} s" + (f", FAILED: {' '.join(failed)}" if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
