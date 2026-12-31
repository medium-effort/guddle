"""Deeply nested addresses and calls inside nested blocks must compile cleanly.

The C front end used to stop silently at a recursion depth of 128; with many
enclosing blocks plus a nested call tree, an address-of token was left
unconsumed and later parsed as binary bitwise AND, truncating a stack pointer
to 32 bits (andl/movslq) or failing the parse.  This test generates a nested
expression over local struct addresses inside 15 nested blocks, compiles it
with gpu2exe, runs it, and checks the value.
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
DEPTH = 15
BLOCKS = 15


def source():
    out = [
        "struct S { long long p; };",
        "extern int printf(const char *, ...);",
        "static void init(struct S* s, long long v) { s->p = v; }",
        "static struct S* add(struct S* self, struct S* o, long long v) { o->p = self->p + v; return o; }",
        "static long long get(struct S* s) { return s->p; }",
        "int main(void) {",
        "  struct S v[128];",
        "  int i;",
        "  for (i = 0; i < 128; i++) v[i].p = 0;",
        "  long long r = 0;",
    ]
    out.extend("{" for _ in range(BLOCKS))
    expr = "(init((&v[0]), 1), (&v[0]))"
    for i in range(DEPTH):
        k = 2 * i + 1
        m = 2 * i + 2
        expr = f"add(({expr}, (&v[{k}])), (&v[{m}]), {i + 1})"
    out.append(f"  r = get({expr});")
    out.append('  printf("%lld\\n", r);')
    out.extend("}" for _ in range(BLOCKS))
    out.append("  return 0;")
    out.append("}")
    return "\n".join(out) + "\n"


def main():
    if not GPU2EXE.is_file():
        print("missing build/gpu2exe.exe", file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="g2e_deep_depth_") as temp:
        work = pathlib.Path(temp)
        src = work / "deep.c"
        exe = work / "deep.exe"
        src.write_text(source(), encoding="utf-8")
        with gpu_guard.acquire("gpu", workspace=ROOT, label="tests/win64/test_deep_expr_depth.py"):
            r = subprocess.run([str(GPU2EXE), str(src), "-o", str(exe)], cwd=str(work),
                               capture_output=True, text=True, timeout=120)
        if r.returncode or not exe.is_file():
            print("FAILED to build:", (r.stdout + r.stderr)[:1000])
            return 1
        r = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
        got = r.stdout.strip()
        if r.returncode != 0 or got != str(DEPTH):
            print("FAILED: exit", r.returncode, "want", DEPTH, "got", repr(got))
            return 1
        print(f"ok: deep expression over local addresses compiled and returned {got}")
        return 0


if __name__ == "__main__":
    sys.exit(main())
