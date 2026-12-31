"""Short-circuit and ternary side effects must not leak into later reads.

Compiles a small C program with gpu2exe and runs it: assignments inside the
skipped side of &&/|| and inside non-taken ternary arms must stay conditional
instead of being treated as unconditional constants.
"""
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD = ROOT / "build"
sys.path.insert(0, str(ROOT / "scripts"))
import gpu_guard  # noqa: E402
import toolchain_paths  # noqa: E402

GPU2EXE = toolchain_paths.exe_path(BUILD)

SOURCE = r'''extern int printf(const char *, ...);
static __declspec(noinline) int zero(void) { return 0; }
static __declspec(noinline) int one(void) { return 1; }
static int hits = 0;
static __declspec(noinline) int mark(void) { hits = hits + 1; return 1; }
int main(void) {
    int a = 0;
    int r1 = zero() && (a = 1);
    printf("%d %d %d\n", r1, a, hits);
    int b = 0;
    int r2 = one() || (b = 1);
    printf("%d %d %d\n", r2, b, hits);
    int c = 0;
    int r3 = zero() && (mark(), (c = 7), mark());
    printf("%d %d %d\n", r3, c, hits);
    int d = 0;
    int r4 = one() || (mark(), (d = 8), mark());
    printf("%d %d %d\n", r4, d, hits);
    int e = 3;
    int r5 = zero() ? (e = 4) : (e + 1);
    printf("%d %d\n", r5, e);
    int f = 5;
    int r6 = one() ? (f + 1) : (f = 6);
    printf("%d %d\n", r6, f);
    return 0;
}
'''


def main():
    if not GPU2EXE.is_file():
        print("missing build/gpu2exe.exe", file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="g2e_short_circuit_") as temp:
        work = pathlib.Path(temp)
        src = work / "short_circuit.c"
        exe = work / "short_circuit.exe"
        src.write_text(SOURCE, encoding="utf-8")
        with gpu_guard.acquire("gpu", workspace=ROOT, label="tests/win64/test_short_circuit.py"):
            r = subprocess.run([str(GPU2EXE), str(src), "-o", str(exe)], cwd=str(work),
                               capture_output=True, text=True, timeout=120)
        if r.returncode or not exe.is_file():
            print("FAILED to build:", r.stdout, r.stderr)
            return 1
        r = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
        got = r.stdout.replace("\r\n", "\n").strip()
        want = "0 0 0\n1 0 0\n0 0 0\n1 0 0\n4 3\n6 5"
        if r.returncode != 0 or got != want:
            print("FAILED: exit", r.returncode)
            print("want:", repr(want))
            print("got: ", repr(got))
            return 1
        print("ok: short-circuit and ternary side effects stay conditional")
        return 0


if __name__ == "__main__":
    sys.exit(main())
