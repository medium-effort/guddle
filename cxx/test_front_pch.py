"""CPU-only pre-indexed header snapshot (PCH) parity and timing test.

    python cxx/test_front_pch.py

Builds a large synthetic header prefix, emits a GXPCH001 snapshot with
`front --cpu --emit-pch`, then checks that `front --cpu --use-pch` produces
byte-identical generated C and token checksums versus the normal non-PCH path
for two TUs (full input and suffix-only input), and that using the snapshot is
faster than lexing and indexing the full header prefix again.
"""
import os
import pathlib
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
BUILD = ROOT / "build"
FRONT = BUILD / "front.cpu.exe"


def make_header(n):
    parts = ['#line 1 "heavy_header.hpp"\n', "// synthetic stop markers _Raise_handler; _Xlength_error(\n", "namespace hdr {\n"]
    for i in range(n):
        parts.append(
            f"struct HS{i} {{ int a{i}; int b{i}; int get() const {{ return a{i} + b{i}; }} "
            f"int calc(int x) const {{ return get() + x * {i + 1}; }} }};\n"
        )
        parts.append(
            f"template<class T> struct HT{i} {{ T v; T twice() const {{ return v + v; }} "
            f"T sub(T x) const {{ return v - x; }} }};\n"
        )
        parts.append(f"inline int hf{i}(int x) {{ return x * {i + 2} + {i}; }}\n")
    parts.append("}\n")
    return "".join(parts)


SUFFIX_A = """#line 1 "suffix_a.cpp"
int use_a(int x) {
    hdr::HS0 h; h.a0 = x;
    hdr::HT1<int> t; t.v = x;
    return h.get() + t.twice() + hdr::hf1(x) + hdr::HS7{}.calc(x);
}
int main() { return use_a(3) == 3 + 6 + 9 + 7 * 3 ? 0 : 1; }
"""

SUFFIX_B = """#line 1 "suffix_b.cpp"
int use_b(int x) {
    hdr::HS5 h; h.a5 = x;
    hdr::HT2<int> t; t.v = x;
    return h.calc(x) + t.sub(x) + hdr::hf2(x);
}
"""


def run(args, timeout=120):
    t0 = time.perf_counter()
    p = subprocess.run([str(FRONT)] + args, capture_output=True, text=True, errors="replace", timeout=timeout)
    return p.returncode, time.perf_counter() - t0, p.stdout, p.stderr


def main():
    if not FRONT.exists():
        print("missing %s; run cxx\\build.ps1 -HostOnly first" % FRONT, file=sys.stderr)
        return 2
    n = 20000
    header = make_header(n)
    with tempfile.TemporaryDirectory(prefix="g2e_pch_") as td:
        work = pathlib.Path(td)
        hpath = work / "heavy_header.i"
        full_a = work / "tu_a.i"
        full_b = work / "tu_b.i"
        suffix_b = work / "tu_b_suffix.i"
        pch = work / "heavy.pch"
        hpath.write_text(header, encoding="utf-8")
        full_a.write_text(header + SUFFIX_A, encoding="utf-8")
        full_b.write_text(header + SUFFIX_B, encoding="utf-8")
        suffix_b.write_text(SUFFIX_B, encoding="utf-8")

        rc, _, out, err = run(["--cpu", "--emit-pch", str(pch), str(hpath)])
        if rc != 0 or not pch.is_file() or pch.read_bytes()[:8] != b"GXPCH001":
            print("FAIL emit-pch (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1

        def compile_c(inp, out_c, use_pch=False):
            args = ["--cpu", "--all"]
            if use_pch:
                args += ["--use-pch", str(pch)]
            args += [str(inp), str(out_c)]
            return run(args)

        for name, inp in (("A", full_a), ("B", full_b)):
            base_c = work / ("base%s.c" % name)
            pch_c = work / ("pch%s.c" % name)
            rc1, _, _, e1 = compile_c(inp, base_c, False)
            rc2, _, _, e2 = compile_c(inp, pch_c, True)
            if rc1 != 0 or rc2 != 0:
                print("FAIL compile %s: base=%d (%s) pch=%d (%s)" % (name, rc1, e1[:160], rc2, e2[:160]))
                return 1
            if base_c.read_bytes() != pch_c.read_bytes():
                print("FAIL output parity %s: base=%d pch=%d bytes" % (name, base_c.stat().st_size, pch_c.stat().st_size))
                return 1
            # Token checksum parity.
            rc1, _, o1, e1 = run(["--cpu", "--tokens", str(inp)])
            rc2, _, o2, e2 = run(["--cpu", "--use-pch", str(pch), "--tokens", str(inp)])
            if rc1 != 0 or rc2 != 0 or o1 != o2:
                print("FAIL token parity %s rc=%d/%d: base=%r pch=%r err=%r/%r" % (name, rc1, rc2, o1[:120], o2[:120], e1[:160], e2[:160]))
                return 1
            print("ok    payload parity TU %s (%d C bytes)" % (name, base_c.stat().st_size))

        # Suffix-only input (the header bytes are supplied by the snapshot).
        base_b = work / "baseB.c"
        suf_b = work / "sufB.c"
        rc, _, _, err = compile_c(suffix_b, suf_b, True)
        if rc != 0 or suf_b.read_bytes() != base_b.read_bytes():
            print("FAIL suffix-only input parity (%d): %s" % (rc, err[:200]))
            return 1
        print("ok    suffix-only input parity")

        # A cl /P preprocessed TU starts with a per-TU "#line 1" line before the
        # shared header prefix. Keep that line in the compile text and still use
        # the snapshot, producing byte-identical output to the non-PCH path.
        lead_header = '#line 1 "shared.hpp"\nnamespace hdr { struct S { int a; int get() const { return a; } }; inline int hf(int x) { return x + 1; } }\n'
        lead_body_a = "int use_a(int x) { hdr::S s; s.a = x; return s.get() + hdr::hf(x); }\nint main() { return use_a(3) == 4 ? 0 : 1; }\n"
        lead_body_b = "int use_b(int x) { hdr::S s; s.a = x; return s.get() + hdr::hf(x); }\n"
        lead_pch = work / "lead.pch"
        hpath.write_text(lead_header, encoding="utf-8")
        rc, _, out, err = run(["--cpu", "--emit-pch", str(lead_pch), str(hpath)])
        if rc != 0 or not lead_pch.is_file():
            print("FAIL lead emit-pch (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        for name, body in (("A", lead_body_a), ("B", lead_body_b)):
            stem = name.lower()
            real_c = work / ("real%s.i" % name)
            real_c.write_text('#line 1 "real%s.cpp"\r\n' % stem + lead_header + '#line 2 "real%s.cpp"\r\n' % stem + body, encoding="utf-8")
            real_base = work / ("realbase%s.c" % name)
            real_pch = work / ("realpch%s.c" % name)
            rc1, _, _, e1 = compile_c(real_c, real_base, False)
            rc2, _, _, e2 = run(["--cpu", "--all", "--use-pch", str(lead_pch), str(real_c), str(real_pch)])
            if rc1 != 0 or rc2 != 0:
                print("FAIL leading #line compile %s: base=%d (%s) pch=%d (%s)" % (name, rc1, e1[:160], rc2, e2[:160]))
                return 1
            if real_base.read_bytes() != real_pch.read_bytes():
                print("FAIL leading #line output parity %s: base=%d pch=%d bytes" % (name, real_base.stat().st_size, real_pch.stat().st_size))
                return 1
            rc1, _, o1, e1 = run(["--cpu", "--tokens", str(real_c)])
            rc2, _, o2, e2 = run(["--cpu", "--use-pch", str(lead_pch), "--tokens", str(real_c)])
            if rc1 != 0 or rc2 != 0 or o1 != o2:
                print("FAIL leading #line token parity %s rc=%d/%d: base=%r pch=%r err=%r/%r" % (name, rc1, rc2, o1[:120], o2[:120], e1[:160], e2[:160]))
                return 1
            print("ok    leading #line input parity TU %s (%d C bytes)" % (name, real_base.stat().st_size))

        # Leading declarations or stateful pragmas before the PCH anchor must be
        # rejected instead of silently omitted from the token stream.
        reject_preludes = (
            ("leading declaration", "struct Lead { int x; };\nint lead_global = 1;\n"),
            ("leading pragma pack", "#pragma pack(push, 1)\n"),
        )
        for label, prelude in reject_preludes:
            bad_in = work / ("lead_bad_%s.i" % label.replace(" ", "_"))
            bad_in.write_text('#line 1 "bad.cpp"\r\n' + prelude + lead_header +
                              '#line 2 "bad.cpp"\r\nint bad_use(int x) { hdr::S s; s.a = x; return s.get(); }\n',
                              encoding="utf-8")
            bad_out = work / ("lead_bad_%s.c" % label.replace(" ", "_"))
            rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(lead_pch), str(bad_in), str(bad_out)])
            if rc == 0 or "leading text before prefix is not token-free" not in err:
                print("FAIL %s was not rejected (rc=%d): %s" % (label, rc, err[:200]))
                return 1
            print("ok    rejects leading non-inert prelude: %s" % label)

        # Direct IR bundle parity with PCH and a per-TU #line prelude.
        shared_ir = ('#line 1 "shared_ir.hpp"\n'
                     "inline int shared_ir_add(int a, int b) { return a + b; }\n"
                     "struct HIr { int v; int get() const { return v; } };\n")
        shared_ir_path = work / "shared_ir.hpp.i"
        shared_ir_pch = work / "shared_ir.pch"
        shared_ir_path.write_text(shared_ir, encoding="utf-8")
        rc, _, out, err = run(["--cpu", "--emit-pch", str(shared_ir_pch), str(shared_ir_path)])
        if rc != 0 or not shared_ir_pch.is_file():
            print("FAIL direct IR emit-pch (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        for name, body in (
            ("A", "int use_ir_a(int x) { HIr h; h.v = x; return shared_ir_add(h.get(), 3); }\n"),
            ("B", "int use_ir_b(int x) { HIr h; h.v = x; return shared_ir_add(h.get(), 7); }\n"),
        ):
            stem = name.lower()
            ir_in = work / ("ir_%s.i" % stem)
            ir_in.write_text('#line 1 "ir_%s.cpp"\r\n' % stem + shared_ir + '#line 2 "ir_%s.cpp"\r\n' % stem + body,
                             encoding="utf-8")
            ir_base = work / ("ir_base_%s.bin" % stem)
            ir_pch_out = work / ("ir_pch_%s.bin" % stem)
            rc1, _, _, e1 = run(["--cpu", "--export-all", "--ir-bundle", str(ir_base), str(ir_in)])
            rc2, _, _, e2 = run(["--cpu", "--export-all", "--ir-bundle", str(ir_pch_out), "--use-pch",
                                 str(shared_ir_pch), str(ir_in)])
            if rc1 != 0 or rc2 != 0:
                print("FAIL direct IR bundle %s: base=%d (%s) pch=%d (%s)" % (
                    name, rc1, e1[:160], rc2, e2[:160]))
                return 1
            if ir_base.read_bytes() != ir_pch_out.read_bytes():
                print("FAIL direct IR bundle parity %s: base=%d pch=%d bytes" % (
                    name, ir_base.stat().st_size, ir_pch_out.stat().st_size))
                return 1
            print("ok    direct IR bundle parity TU %s (%d bytes)" % (name, ir_base.stat().st_size))

        # Corrupt/version/truncation rejection.
        raw = bytearray(pch.read_bytes())
        bad = work / "bad_version.pch"
        bad.write_bytes(b"GXPCH999" + bytes(raw[8:]))
        rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad), str(full_a), str(work / "bad.c")])
        if rc == 0:
            print("FAIL accepted bad PCH version")
            return 1
        bad = work / "bad_trunc.pch"
        bad.write_bytes(bytes(raw[: len(raw) // 2]))
        rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad), str(full_a), str(work / "bad.c")])
        if rc == 0:
            print("FAIL accepted truncated PCH")
            return 1
        raw[len(raw) - 10] ^= 0x40
        bad = work / "bad_sum.pch"
        bad.write_bytes(raw)
        rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad), str(full_a), str(work / "bad.c")])
        if rc == 0:
            print("FAIL accepted corrupted PCH")
            return 1
        # Trivial or incomplete prefixes are rejected by --emit-pch.
        blank = work / "blank.i"
        blank.write_text("\r\n" * 16, encoding="utf-8")
        blank_pch = work / "blank.pch"
        rc, _, _, err = run(["--cpu", "--emit-pch", str(blank_pch), str(blank)])
        if rc == 0 or blank_pch.exists():
            print("FAIL accepted whitespace-only PCH prefix")
            return 1
        comment = work / "comment.i"
        comment.write_text("// comments only\n", encoding="utf-8")
        comment_pch = work / "comment.pch"
        rc, _, _, err = run(["--cpu", "--emit-pch", str(comment_pch), str(comment)])
        if rc == 0 or comment_pch.exists():
            print("FAIL accepted declaration-free PCH prefix")
            return 1
        partial = work / "partial.i"
        partial.write_text("int partial_var;", encoding="utf-8")
        partial_pch = work / "partial.pch"
        rc, _, _, err = run(["--cpu", "--emit-pch", str(partial_pch), str(partial)])
        if rc == 0 or partial_pch.exists():
            print("FAIL accepted non-line-ended PCH prefix")
            return 1
        # A snapshot whose header claims no declarations must be rejected on use.
        bad_items = work / "bad_items.pch"
        mut = bytearray(pch.read_bytes())
        mut[88:92] = (0).to_bytes(4, "little")  # items counter in GXPCH001 header
        bad_items.write_bytes(mut)
        rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad_items), str(full_a), str(work / "bad_items.c")])
        if rc == 0:
            print("FAIL accepted declaration-free PCH snapshot")
            return 1
        print("ok    trivial/incomplete PCH prefix and snapshot rejection")

        print("ok    invalid PCH rejection")

        # Timing: normal full-prefix compile vs PCH-assisted compile, median of 5 warm runs.
        base_t, pch_t = [], []
        compile_c(full_a, work / "baseA.c", False)
        compile_c(full_a, work / "pchA.c", True)
        for _ in range(5):
            rc1, dt1, _, _ = compile_c(full_a, work / "baseA.c", False)
            rc2, dt2, _, _ = compile_c(full_a, work / "pchA.c", True)
            if rc1 != 0 or rc2 != 0:
                print("FAIL timing compile (%d/%d)" % (rc1, rc2))
                return 1
            base_t.append(dt1)
            pch_t.append(dt2)
        bmed, pmed = statistics.median(base_t), statistics.median(pch_t)
        speedup = bmed / pmed if pmed > 0 else 0.0
        print("ok    timing: non-PCH %.1f ms, PCH %.1f ms, speedup %.2fx (pch %.1f MB)" % (
            bmed * 1000.0, pmed * 1000.0, speedup, pch.stat().st_size / 1e6))
        if speedup < 1.1:
            print("FAIL PCH speedup %.2fx below 1.1x" % speedup)
            return 1
    print("PCH parity and timing tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
