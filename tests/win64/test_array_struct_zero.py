"""Struct arrays initialized with {0} must zero-fill without dereferencing NULL.

The C front end used to emit a 12-byte struct copy from a scalar zero after
zeroing the array, and the optimizer could rewrite the self-xor in the stack
zeroing sequence into xor eax,r8d, leaving a nonzero fill byte.  This test
compiles a function with the same shape as libdeflate's
gdeflate_write_sequences and checks every field is zero and survived.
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

struct deferred_copy { unsigned round; unsigned offset_bits; unsigned offset_bitcount; };
struct outer { struct deferred_copy in; unsigned z; };
struct seq { unsigned litrunlen_and_length; };

static __declspec(noinline) unsigned write_sequences(const struct seq* sequences,
                                                     const unsigned char* in_next) {
    const struct seq* seq = sequences;
    struct deferred_copy copies[32] = {0};
    struct outer nested[4] = {0};
    struct outer nested2[3] = {{0}};
    unsigned sum = 0;
    int i;
    for (i = 0; i < 32; i++)
        sum += copies[i].round + copies[i].offset_bits + copies[i].offset_bitcount;
    for (i = 0; i < 4; i++)
        sum += nested[i].in.round + nested[i].in.offset_bits + nested[i].in.offset_bitcount + nested[i].z;
    for (i = 0; i < 3; i++)
        sum += nested2[i].in.round + nested2[i].in.offset_bits + nested2[i].in.offset_bitcount + nested2[i].z;
    return sum + (seq->litrunlen_and_length & 0xFFu) + in_next[0];
}

int main(void) {
    struct seq s = {0x12345600u};
    unsigned char in[1] = {0x55};
    unsigned v = write_sequences(&s, in);
    printf("%u\n", v);
    return v == 0x55u ? 0 : 1;
}
'''


def main():
    if not GPU2EXE.is_file():
        print("missing build/gpu2exe.exe", file=sys.stderr)
        return 2
    with tempfile.TemporaryDirectory(prefix="g2e_array_struct_zero_") as temp:
        work = pathlib.Path(temp)
        src = work / "array_zero.c"
        exe = work / "array_zero.exe"
        src.write_text(SOURCE, encoding="utf-8")
        with gpu_guard.acquire("gpu", workspace=ROOT, label="tests/win64/test_array_struct_zero.py"):
            r = subprocess.run([str(GPU2EXE), str(src), "-o", str(exe)], cwd=str(work),
                               capture_output=True, text=True, timeout=120)
        if r.returncode or not exe.is_file():
            print("FAILED to build:", (r.stdout + r.stderr)[:1000])
            return 1
        r = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
        got = r.stdout.replace("\r\n", "\n").strip()
        if r.returncode != 0 or got != "85":
            print("FAILED: exit", r.returncode, "want 85 got", repr(got))
            return 1
        print("ok: struct array {0} zero-filled without NULL copy or nonzero fill")
        return 0


if __name__ == "__main__":
    sys.exit(main())
