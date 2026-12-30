"""CPU-only verification harness for the Phase 3B direct Node[] -> IrOp prototype.

Preprocesses cxx/tests/*.cpp with MSVC cl /EP (same flags as cxx/test.py), then
runs build/front.cpu.exe --cpu --ir on each valid test and aggregates the JSON
lowering report: functions lowered, instruction counts, validation errors,
opcode histogram, and gaps by construct.

    python cxx/test_to_ir.py                  all valid tests
    python cxx/test_to_ir.py a_overload b_class  tests whose stem matches

The harness exits nonzero if the front end crashes, a test cannot be preprocessed,
or any lowered function produces a validation error. Gaps are expected while the
prototype is partial and are reported explicitly; pass --strict to also fail when
any reachable function has a gap.
"""
import argparse
import concurrent.futures as cf
import json
import os
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
BUILD = HERE.parent / "build"
WORK = BUILD / "to_ir_work"


def msvc_env():
    vswhere = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = subprocess.run([vswhere, "-latest", "-products", "*", "-property", "installationPath"],
                        capture_output=True, text=True).stdout.strip()
    out = subprocess.run(f'"{vs}\\VC\\Auxiliary\\Build\\vcvars64.bat" >nul 2>&1 && set',
                         shell=True, capture_output=True, text=True).stdout
    return dict(l.split("=", 1) for l in out.splitlines() if "=" in l)


def run(cmd, cwd, env=None, timeout=45):
    try:
        p = subprocess.run([str(c) for c in cmd], cwd=cwd, env=env, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, b"", f"timed out after {timeout} s".encode()


def one_test(test, front, env):
    WORK.mkdir(parents=True, exist_ok=True)
    pre = WORK / (test.stem + ".i")
    code, out, err = run(["cl", "/nologo", "/std:c++17", "/D_HAS_EXCEPTIONS=0", "/EP", "%s" % test],
                         WORK, env, timeout=60)
    if code != 0 or not out:
        return test.stem, None, "cl /EP failed: " + (err.decode("utf-8", "replace") or out.decode("utf-8", "replace"))[:300]
    pre.write_bytes(out)
    code, out, err = run([front, "--cpu", "--ir", pre], WORK, env, timeout=45)
    text = out.decode("utf-8", "replace")
    if code != 0:
        return test.stem, None, "front --ir exit %d: %s" % (code, err.decode("utf-8", "replace")[:300])
    try:
        data = json.loads(text)
    except Exception as e:
        return test.stem, None, "bad JSON from front: %s: %s" % (e, text[:200])
    return test.stem, data, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("names", nargs="*")
    ap.add_argument("--strict", action="store_true", help="fail if any reachable function has a lowering gap")
    ap.add_argument("--json", help="write the aggregate JSON report to this path")
    a = ap.parse_args()
    front = BUILD / "front.cpu.exe"
    if not front.exists():
        print("missing build/front.cpu.exe; run cxx\\build.ps1 -HostOnly first", file=sys.stderr)
        return 2
    env = msvc_env()
    os.environ["PATH"] = env.get("Path", env.get("PATH", "")) + os.pathsep + os.environ.get("PATH", "")
    tests = [t for t in sorted((HERE / "tests").glob("*.cpp"))
             if not t.stem.startswith("x_") and (not a.names or any(n in t.stem for n in a.names))]
    results = {}
    with cf.ThreadPoolExecutor(max_workers=4) as pool:
        futs = {pool.submit(one_test, t, front, env): t for t in tests}
        for f in cf.as_completed(futs):
            stem, data, err = f.result()
            results[stem] = (data, err)
    print("Phase 3B Node[] -> IrOp prototype verification (CPU)")
    print("front: %s | tests: %d" % (front.name, len(tests)))
    print("validation: prologue/epilogue, branch targets and target flags, register operands, RBP frame bounds, call symbol kinds/ids, RET termination")
    print()
    agg = dict(functions_total=0, functions_lowered=0, functions_with_gap=0, total_ops=0, validation_errors=0, symbols=0)
    gap_kinds = Counter()
    gap_examples = {}
    gap_functions = defaultdict(list)
    hist = Counter()
    test_rows = []
    bad_tests = 0
    for stem in sorted(results):
        data, err = results[stem]
        if data is None:
            bad_tests += 1
            print("FAIL  %-14s %s" % (stem, err))
            continue
        lowered = data["functions_lowered"]
        total = data["functions_total"]
        ops = data["total_ops"]
        verr = data["validation_errors"]
        test_rows.append((stem, lowered, total, ops, verr, data))
        for k in agg:
            agg[k] += data.get(k, 0)
        for k, v in data.get("op_hist", {}).items():
            hist[k] += v
        for fn in data.get("functions", []):
            if not fn.get("lowered"):
                k = fn.get("gap_kind", "internal")
                gap_kinds[k] += 1
                gap_functions[k].append("%s:%s" % (stem, fn.get("name", "?")))
                if k not in gap_examples:
                    gap_examples[k] = fn.get("gap", "")
    for stem, lowered, total, ops, verr, data in test_rows:
        status = "ok    " if verr == 0 else "VALIDATION-ERR"
        print("%-21s %-14s lowered %3d/%-3d ops %6d errors %d" % (status, stem, lowered, total, ops, verr))
    print()
    print("Totals: tests %d ok, %d failed to run | functions lowered %d/%d (%d with gaps) | IR ops %d | validation errors %d | symbols %d" % (
        len(test_rows), bad_tests, agg["functions_lowered"], agg["functions_total"],
        agg["functions_with_gap"], agg["total_ops"], agg["validation_errors"], agg["symbols"]))
    if agg["functions_lowered"]:
        print("Average ops per lowered function: %.1f" % (agg["total_ops"] / agg["functions_lowered"]))
    print()
    print("Opcode histogram (top 25):")
    for op, n in hist.most_common(25):
        print("  %-20s %7d" % (op, n))
    print()
    print("IR gaps by construct (%d kinds, %d functions):" % (len(gap_kinds), sum(gap_kinds.values())))
    for k, n in gap_kinds.most_common():
        ex = gap_examples.get(k, "")
        sample = ", ".join(gap_functions[k][:3])
        if len(gap_functions[k]) > 3:
            sample += ", ..."
        print("  %-20s %4d  e.g. %s | %s" % (k, n, ex[:110], sample))
    if a.json:
        out = dict(tests=[dict(stem=s, lowered=l, total=t, ops=o, validation_errors=e, report=d)
                         for s, l, t, o, e, d in test_rows],
                   totals=agg, op_hist=dict(hist), gaps=dict(gap_kinds),
                   gap_examples=gap_examples,
                   gap_functions={k: v for k, v in gap_functions.items()},
                   failed_tests=[s for s, (d, e) in results.items() if d is None])
        Path(a.json).write_text(json.dumps(out, indent=1), encoding="utf-8")
    failed = bad_tests > 0 or any(r[4] for r in test_rows)
    if a.strict and agg["functions_with_gap"]:
        failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
