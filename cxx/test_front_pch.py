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
import re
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


def run(args, timeout=120, env=None):
    t0 = time.perf_counter()
    p = subprocess.run([str(FRONT)] + args, capture_output=True, text=True, errors="replace", timeout=timeout, env=env)
    return p.returncode, time.perf_counter() - t0, p.stdout, p.stderr


def start_front_worker(args, cwd, env=None):
    return subprocess.Popen([str(FRONT), "--front-worker"] + args, cwd=str(cwd), env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def worker_read_exact(stream, n):
    chunks = []
    left = n
    while left > 0:
        part = stream.read(left)
        if not part:
            raise EOFError("front worker closed stdout early")
        chunks.append(part)
        left -= len(part)
    return b"".join(chunks)


def normalize_front_stdout(text):
    return re.sub(r"(read|translated) [0-9.]+ ms", r"\1 <ms> ms", text)


def front_worker_call(proc, cwd, args):
    if proc.poll() is not None:
        raise RuntimeError("front worker exited before request rc=%s stderr=%r" % (
            proc.returncode, proc.stderr.read()[:400]))
    cwd_bytes = str(cwd).encode("utf-8")
    frame = bytearray(b"FWK1")
    frame += len(cwd_bytes).to_bytes(4, "little") + cwd_bytes
    frame += len(args).to_bytes(4, "little")
    for arg in args:
        raw = str(arg).encode("utf-8")
        frame += len(raw).to_bytes(4, "little") + raw
    try:
        proc.stdin.write(bytes(frame))
        proc.stdin.flush()
    except OSError:
        raise RuntimeError("front worker write failed rc=%s stderr=%r" % (
            proc.poll(), proc.stderr.read()[:400] if proc.poll() is not None else b"<running>"))
    head = worker_read_exact(proc.stdout, 20)
    if head[:4] != b"FWR1":
        raise ValueError("bad front worker response magic: %r" % head[:4])
    rc = int.from_bytes(head[4:8], "little", signed=True)
    status = int.from_bytes(head[8:12], "little")
    out_len = int.from_bytes(head[12:16], "little")
    err_len = int.from_bytes(head[16:20], "little")
    out = worker_read_exact(proc.stdout, out_len)
    err = worker_read_exact(proc.stdout, err_len)
    return rc, status, out.replace(b"\r\n", b"\n").decode("utf-8", errors="replace"), \
        err.replace(b"\r\n", b"\n").decode("utf-8", errors="replace")


MASK64 = (1 << 64) - 1


def pch_mix64(h, v):
    h = (h ^ ((v + 0x9E3779B97F4A7C15 + ((h << 6) & MASK64) + (h >> 2)) & MASK64)) & MASK64
    return (h * 1099511628211) & MASK64


def pch_payload_hash(data):
    h = 14695981039346656037
    i = 0
    n = len(data)
    while i + 8 <= n:
        h = pch_mix64(h, int.from_bytes(data[i:i + 8], "little"))
        i += 8
    if i < n:
        v = int.from_bytes(data[i:] + b"\x00" * (8 - (n - i)), "little")
        h = pch_mix64(h, v)
    return h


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

        # A prefix ending in a whitespace-only lexer piece stores LexState.end
        # as the ~0u sentinel. A leading-prelude TU (prefix_at32 > 0) must
        # preserve that sentinel instead of overflowing the offset check.
        sentinel_header = lead_header + "\n" * 300
        sentinel_path = work / "sentinel_header.i"
        sentinel_pch = work / "sentinel.pch"
        sentinel_path.write_text(sentinel_header, encoding="utf-8")
        rc, _, out, err = run(["--cpu", "--emit-pch", str(sentinel_pch), str(sentinel_path)])
        if rc != 0 or not sentinel_pch.is_file():
            print("FAIL sentinel emit-pch (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        sentinel_bytes = sentinel_pch.read_bytes()
        if len(sentinel_bytes) < 144 or sentinel_bytes[140:144] != b"\xff\xff\xff\xff":
            print("FAIL sentinel PCH fixture did not store LexState.end=~0u")
            return 1
        sentinel_in = work / "sentinel_in.i"
        sentinel_base = work / "sentinel_base.c"
        sentinel_out = work / "sentinel_out.c"
        sentinel_in.write_text('#line 1 "sentinel.cpp"\r\n' + sentinel_header +
                               '#line 2 "sentinel.cpp"\r\n' + lead_body_a, encoding="utf-8")
        rc1, _, _, e1 = compile_c(sentinel_in, sentinel_base, False)
        rc2, _, _, e2 = run(["--cpu", "--all", "--use-pch", str(sentinel_pch), str(sentinel_in), str(sentinel_out)])
        if rc1 != 0 or rc2 != 0:
            print("FAIL leading-prelude sentinel PCH compile: base=%d (%s) pch=%d (%s)" % (
                rc1, e1[:160], rc2, e2[:160]))
            return 1
        if sentinel_base.read_bytes() != sentinel_out.read_bytes():
            print("FAIL leading-prelude sentinel PCH output parity")
            return 1
        rc1, _, o1, e1 = run(["--cpu", "--tokens", str(sentinel_in)])
        rc2, _, o2, e2 = run(["--cpu", "--use-pch", str(sentinel_pch), "--tokens", str(sentinel_in)])
        if rc1 != 0 or rc2 != 0 or o1 != o2:
            print("FAIL leading-prelude sentinel PCH token parity rc=%d/%d: %s / %s" % (
                rc1, rc2, e1[:160], e2[:160]))
            return 1
        print("ok    leading-prelude PCH preserves LexState.end sentinel")

        # UUID source offsets saved in PCH tokens and prefix entities must be
        # relocated by prefix_at32 for a leading-prelude TU.
        uuid_header = (
            '#line 1 "uuid_shared.hpp"\n'
            "typedef struct _GUID { unsigned long Data1; unsigned short Data2; "
            "unsigned short Data3; unsigned char Data4[8]; } GUID;\n"
            'struct __declspec(uuid("01020304-0506-0708-090a-0b0c0d0e0f10")) UuidPch { int v; };\n'
        )
        uuid_body = "unsigned long uuid_from_pch() { GUID g = __uuidof(UuidPch); return g.Data1; }\n"
        uuid_path = work / "uuid_header.i"
        uuid_pch = work / "uuid.pch"
        uuid_path.write_text(uuid_header, encoding="utf-8")
        rc, _, out, err = run(["--cpu", "--emit-pch", str(uuid_pch), str(uuid_path)])
        if rc != 0 or not uuid_pch.is_file():
            print("FAIL uuid emit-pch (%d): %s %s" % (rc, out[:200], err[:200]))
            return 1
        uuid_in = work / "uuid_tu.i"
        uuid_base = work / "uuid_base.c"
        uuid_out = work / "uuid_pch.c"
        uuid_in.write_text('#line 1 "uuid_tu.cpp"\r\n' + uuid_header +
                           '#line 7 "uuid_tu.cpp"\r\n' + uuid_body, encoding="utf-8")
        rc1, _, _, e1 = compile_c(uuid_in, uuid_base, False)
        rc2, _, _, e2 = run(["--cpu", "--all", "--use-pch", str(uuid_pch), str(uuid_in), str(uuid_out)])
        if rc1 != 0 or rc2 != 0:
            print("FAIL leading-prelude uuid PCH compile: base=%d (%s) pch=%d (%s)" % (
                rc1, e1[:160], rc2, e2[:160]))
            return 1
        uuid_expected = b"{ 16909060UL, 1286, 1800, { 9, 10, 11, 12, 13, 14, 15, 16 } }"
        uuid_base_bytes = uuid_base.read_bytes()
        uuid_pch_bytes = uuid_out.read_bytes()
        if uuid_base_bytes != uuid_pch_bytes or uuid_expected not in uuid_base_bytes:
            print("FAIL leading-prelude uuid PCH output parity (base=%d pch=%d expected=%s)" % (
                len(uuid_base_bytes), len(uuid_pch_bytes), uuid_expected in uuid_base_bytes))
            return 1
        rc1, _, o1, e1 = run(["--cpu", "--tokens", str(uuid_in)])
        rc2, _, o2, e2 = run(["--cpu", "--use-pch", str(uuid_pch), "--tokens", str(uuid_in)])
        if rc1 != 0 or rc2 != 0 or o1 != o2:
            print("FAIL leading-prelude uuid PCH token parity rc=%d/%d: %s / %s" % (
                rc1, rc2, e1[:160], e2[:160]))
            return 1
        print("ok    leading-prelude PCH relocates uuid token and entity offsets")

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

        # Malformed table counters and hash-table DoS counts in an otherwise valid header.
        valid_pch = pch.read_bytes()
        saved_mask = int.from_bytes(valid_pch[76:80], "little")

        def mutated_counts(pairs):
            mut = bytearray(valid_pch)
            for idx, val in pairs:
                off = 96 + 4 * idx  # first table counter after stop_bits in GXPCH001 header
                mut[off:off + 4] = (val & 0xFFFFFFFF).to_bytes(4, "little")
            return bytes(mut)

        malformed_counts = (
            ("ENT over capacity", [(0, (1 << 26) - 1)]),
            ("TPAR over capacity", [(1, (1 << 26) - 1)]),
            ("PAR over capacity", [(2, (1 << 26) - 1)]),
            ("TYPE over capacity", [(3, (1 << 26) - 1)]),
            ("LIST over capacity", [(4, (1 << 28) - 1)]),
            ("INST over capacity", [(5, (1 << 26) - 1)]),
            ("MEMO over capacity", [(6, (1 << 26) - 1)]),
            ("NODE over capacity", [(7, 1 << 24)]),
            ("INST extreme", [(5, 0xFFFFFFFF)]),
            ("MEMO extreme", [(6, 0xFFFFFFFF)]),
            ("ENT beyond mask", [(0, (saved_mask + 2) & 0xFFFFFFFF)]),
            ("ERR counter nonzero", [(8, 1)]),
            ("FULL counter nonzero", [(9, 1)]),
        )
        for idx, (label, pairs) in enumerate(malformed_counts):
            bad_pch = work / ("malformed_count_%d.pch" % idx)
            bad_pch.write_bytes(mutated_counts(pairs))
            bad_c = work / ("malformed_count_%d.c" % idx)
            rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad_pch), str(full_a), str(bad_c)])
            if rc == 0 or "PCH:" not in err:
                print("FAIL accepted malformed PCH counter (%s, rc=%d): %s" % (label, rc, err[:200]))
                return 1
            try:
                bad_pch.unlink()
            except OSError:
                pass
            print("ok    rejects malformed PCH counter: %s" % label)

        # Snapshot headers whose table layout matches the payload but whose counts
        # exceed the capacities allocated for the tiny input must be rejected before copy.
        sizes = [int.from_bytes(valid_pch[16 + 4 * i:20 + 4 * i], "little") for i in range(9)]

        def build_pch(counts, tok_stream=b"", prefix=b"a\n", saved_ntok=2):
            cnts = list(counts) + [0, 0]  # ENT..NODE followed by ERR and FULL
            payload = bytearray(prefix)
            payload += tok_stream
            for idx, unit in ((0, sizes[1]), (1, sizes[2]), (2, sizes[3]), (3, sizes[4]), (4, 4),
                              (5, sizes[5]), (6, sizes[6]), (7, sizes[7]), (3, 4), (3, 4)):
                payload += b"\x00" * (cnts[idx] * unit)
            head = bytearray(b"GXPCH001")
            head += (1).to_bytes(4, "little")
            head += (0x01020304).to_bytes(4, "little")
            for sz in sizes:
                head += sz.to_bytes(4, "little")
            head += len(payload).to_bytes(8, "little")
            head += pch_payload_hash(bytes(payload)).to_bytes(8, "little")
            head += len(tok_stream).to_bytes(8, "little")
            head += (1023).to_bytes(4, "little")  # saved_mask
            head += saved_ntok.to_bytes(4, "little")
            head += len(prefix).to_bytes(4, "little")  # prefix_len
            head += (1).to_bytes(4, "little")  # items
            head += (0).to_bytes(4, "little")  # stop_bits
            for c in cnts:
                head += (c & 0xFFFFFFFF).to_bytes(4, "little")
            head += len(prefix).to_bytes(4, "little")  # lex.pos == prefix_len
            head += len(prefix).to_bytes(4, "little")  # lex.end
            head += (0).to_bytes(4, "little")  # lex.al
            head += (0).to_bytes(4, "little")  # lex.attr
            head += bytes(4)  # alv, pack, pd, dl
            head += (0).to_bytes(8, "little")  # pst
            head += (0).to_bytes(4, "little")  # decl seg count
            return bytes(head) + bytes(payload)

        probe_in = work / "tiny_probe.i"
        probe_in.write_text('#line 1 "probe.cpp"\nint pch_probe(void) { return 0; }\n', encoding="utf-8")
        over_capacity = (
            ("ENT", 0, 4500),
            ("TPAR", 1, 4500),
            ("PAR", 2, 4500),
            ("TYPE", 3, 85000),
            ("LIST", 4, 70000),
            ("INST", 5, 4500),
            ("MEMO", 6, 240000),
        )
        for label, idx, count in over_capacity:
            counts = [0] * 8
            counts[0] = 1
            counts[idx] = count
            bad_pch = work / ("over_capacity_%s.pch" % label)
            bad_pch.write_bytes(build_pch(counts))
            bad_c = work / ("over_capacity_%s.c" % label)
            rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad_pch), str(probe_in), str(bad_c)])
            if rc == 0 or "table counts exceed allocated database capacity" not in err:
                print("FAIL over-capacity PCH %s was not rejected (rc=%d): %s" % (label, rc, err[:200]))
                return 1
            try:
                bad_pch.unlink()
            except OSError:
                pass
            print("ok    rejects over-capacity PCH table: %s" % label)

        # A token delta that only fits in u32 after truncation must be rejected.
        wrap_tok = bytes([0, 0, 0, 0]) + bytes([0x80, 0x80, 0x80, 0x80, 0x10, 0, 0, 0])
        wrap_counts = [1, 0, 0, 0, 0, 0, 0, 0]
        bad_pch = work / "token_offset_overflow.pch"
        bad_pch.write_bytes(build_pch(wrap_counts, tok_stream=wrap_tok))
        rc, _, _, err = run(["--cpu", "--all", "--use-pch", str(bad_pch), str(probe_in), str(work / "token_overflow.c")])
        if rc == 0 or "token offset overflow" not in err:
            print("FAIL accepted token offset overflow (rc=%d): %s" % (rc, err[:200]))
            return 1
        print("ok    rejects PCH token offset overflow")

        # Phase 0 profile: off by default, opt-in via env/flag with phase fields.
        rc, _, _, err_off = run(["--cpu", "--use-pch", str(pch), "--tokens", str(suffix_b)])
        if rc != 0 or "[front-profile]" in err_off:
            print("FAIL front profile emitted while disabled (rc=%d): %s" % (rc, err_off[:200]))
            return 1
        prof_file = work / "front_profile.log"
        prof_env = dict(os.environ)
        prof_env["GPU2EXE_FRONT_PROFILE"] = "1"
        prof_env["GPU2EXE_FRONT_PROFILE_FILE"] = str(prof_file)
        prof_c = work / "profC.c"
        rc, _, out_prof, err_prof = run(
            ["--cpu", "--all", "--use-pch", str(pch), str(full_a), str(prof_c)], env=prof_env)
        prof_lines = [ln for ln in prof_file.read_text(encoding="utf-8").splitlines()
                      if ln.startswith("[front-profile]")] if prof_file.is_file() else []
        need_keys = ("wall_ms=", "startup_ms=", "pch_use_ms=", "pch_read_ms=",
                     "pch_header_ms=", "pch_checksum_ms=", "pch_allocate_db_ms=",
                     "pch_copy_tables_ms=", "pch_rebuild_names_ms=", "pch_token_decode_ms=",
                     "pch_suffix_lex_ms=", "pch_brackets_ms=", "pch_declarations_ms=",
                     "pch_wave_reorder_ms=", "compile_ms=", "write_c_ms=",
                     "page_faults_total=", "peak_working_set_kb=")
        base_a_path = work / "baseA.c"
        if (rc != 0 or len(prof_lines) != 1 or "pch_used=1" not in prof_lines[0]
                or any(k not in prof_lines[0] for k in need_keys)
                or not base_a_path.is_file()
                or prof_c.read_bytes() != base_a_path.read_bytes()):
            print("FAIL front profile env file: rc=%d err=%s line=%s" % (
                rc, (out_prof + err_prof)[:200], prof_lines[:1]))
            return 1
        rc, _, _, err_flag = run(["--cpu", "--all", "--front-profile", str(full_a),
                                  str(work / "prof_cli.c")])
        if rc != 0 or "[front-profile]" not in err_flag or "pch_used=0" not in err_flag:
            print("FAIL front profile CLI flag (rc=%d): %s" % (rc, err_flag[:300]))
            return 1
        print("ok    front profile env file and --front-profile flag")

        # Resident worker loop: reuse one worker across several TUs, compare
        # each request against one-shot output/exit/stdout/stderr, and ensure
        # the request-count limit exits cleanly.
        worker = start_front_worker(["--idle-ms", "60000", "--mem-mb", "2048", "--max-requests", "5"], work)
        try:
            requests = (
                ("pch_a", ["--cpu", "--all", "--use-pch", str(pch), str(full_a), str(work / "wk1.c")]),
                ("suffix_b", ["--cpu", "--all", "--use-pch", str(pch), str(suffix_b), str(work / "wk2.c")]),
                ("missing", ["--cpu", str(work / "wk_missing.i"), str(work / "wk_missing.c")]),
                ("plain", ["--cpu", "--all", str(full_a), str(work / "wk_plain.c")]),
                ("pch_a_again", ["--cpu", "--all", "--use-pch", str(pch), str(full_a), str(work / "wk3.c")]),
            )
            for label, wargs in requests:
                ref_args = list(wargs)
                if ref_args[-1].endswith(".c") and "wk_missing" not in ref_args[-1]:
                    ref_args[-1] = str(work / ("ref_" + label + ".c"))
                ry, _, oy, ey = run(ref_args)
                rw, status, ow, ew = front_worker_call(worker, work, wargs)
                if rw != ry or status != 0 or normalize_front_stdout(ow) != normalize_front_stdout(oy) or ew != ey:
                    print("FAIL resident worker %s: one-shot rc=%d pch rc=%d status=%d out=%r/%r err=%r/%r" % (
                        label, ry, rw, status, oy[:120], ow[:120], ey[:160], ew[:160]))
                    return 1
                if "wk_missing" not in wargs[-1]:
                    out_path = pathlib.Path(wargs[-1])
                    ref_path = pathlib.Path(ref_args[-1])
                    if not out_path.is_file() or out_path.read_bytes() != ref_path.read_bytes():
                        print("FAIL resident worker %s output file parity" % label)
                        return 1
            proc_rc = worker.wait(timeout=15)
            if proc_rc != 0:
                print("FAIL resident worker request-limit exit rc=%d" % proc_rc)
                return 1
            print("ok    resident worker parity, state reset and request limit")
        finally:
            if worker.poll() is None:
                worker.kill()
                worker.wait(timeout=5)

        # Cached snapshot invalidation: valid, truncated/corrupt, then restored
        # at the same path must reload or return the one-shot PCH diagnostic.
        cache_path = work / "worker_cache.pch"
        cache_path.write_bytes(lead_pch.read_bytes())
        cache_tu = work / "worker_cache_tu.i"
        cache_tu.write_text('#line 1 "cache_tu.cpp"\r\n' + lead_header +
                            '#line 2 "cache_tu.cpp"\r\n' + lead_body_a, encoding="utf-8")
        cache_worker = start_front_worker(["--idle-ms", "60000", "--mem-mb", "2048", "--max-requests", "3"], work)
        try:
            original_pch = cache_path.read_bytes()
            for step, pch_bytes in (("valid", original_pch), ("corrupt", b"GXPCH001" + b"\0" * 32),
                                    ("restored", original_pch)):
                cache_path.write_bytes(pch_bytes)
                out_a = work / ("worker_cache_%s.c" % step)
                out_b = work / ("ref_cache_%s.c" % step)
                wargs = ["--cpu", "--all", "--use-pch", str(cache_path), str(cache_tu), str(out_a)]
                rargs = ["--cpu", "--all", "--use-pch", str(cache_path), str(cache_tu), str(out_b)]
                ry, _, oy, ey = run(rargs)
                rw, status, ow, ew = front_worker_call(cache_worker, work, wargs)
                if rw != ry or status != 0 or normalize_front_stdout(ow) != normalize_front_stdout(oy) or ew != ey:
                    print("FAIL resident cache %s: one-shot rc=%d pch rc=%d status=%d out=%r/%r err=%r/%r" % (
                        step, ry, rw, status, oy[:120], ow[:120], ey[:160], ew[:160]))
                    return 1
                if ry == 0 and (not out_a.is_file() or out_a.read_bytes() != out_b.read_bytes()):
                    print("FAIL resident cache %s output parity" % step)
                    return 1
            proc_rc = cache_worker.wait(timeout=15)
            if proc_rc != 0:
                print("FAIL resident cache worker exit rc=%d" % proc_rc)
                return 1
            print("ok    resident PCH cache invalidation and reload")
        finally:
            if cache_worker.poll() is None:
                cache_worker.kill()
                cache_worker.wait(timeout=5)

        # Bounded idle timeout exits cleanly without requests.
        idle_worker = start_front_worker(["--idle-ms", "600", "--mem-mb", "2048"], work)
        try:
            time.sleep(0.1)
            if idle_worker.poll() is not None:
                print("FAIL resident worker exited before idle timeout (rc=%d)" % idle_worker.returncode)
                return 1
            idle_rc = idle_worker.wait(timeout=10)
            if idle_rc != 0:
                print("FAIL resident worker idle exit rc=%d" % idle_rc)
                return 1
            print("ok    resident worker bounded idle timeout")
        finally:
            if idle_worker.poll() is None:
                idle_worker.kill()
                idle_worker.wait(timeout=5)

        # Per-request memory cap rejects oversized allocation with rc=9/status 2.
        mem_worker = start_front_worker(["--idle-ms", "500", "--mem-mb", "64", "--max-requests", "1"], work)
        try:
            mw_rc, mw_status, mw_out, mw_err = front_worker_call(
                mem_worker, work, ["--cpu", "--all", str(probe_in), str(work / "mem_limit.c")])
            if mw_rc != 9 or mw_status != 2 or "out of memory" not in mw_err:
                print("FAIL resident memory limit rc=%d status=%d err=%r" % (mw_rc, mw_status, mw_err[:200]))
                return 1
            proc_rc = mem_worker.wait(timeout=10)
            if proc_rc != 0:
                print("FAIL resident memory-limit worker exit rc=%d" % proc_rc)
                return 1
            print("ok    resident worker memory cap")
        finally:
            if mem_worker.poll() is None:
                mem_worker.kill()
                mem_worker.wait(timeout=5)

        # Persistent arena reuse: repeated identical PCH TUs must reuse chunks,
        # keep arena high-water bounded, and stabilize working set/page faults.
        stable_trace = work / "worker_mem_trace.log"
        stable_env = dict(os.environ)
        stable_env["GPU2EXE_FRONT_PROFILE"] = "1"
        stable_env["GPU2EXE_FRONT_PROFILE_FILE"] = str(stable_trace)
        stable_worker = start_front_worker(
            ["--idle-ms", "60000", "--mem-mb", "2048", "--cache-mb", "512", "--max-requests", "4"],
            work, env=stable_env)
        try:
            first_bytes = None
            for i in range(4):
                out_c = work / ("mem_stable_%d.c" % i)
                wargs = ["--cpu", "--all", "--use-pch", str(pch), str(full_a), str(out_c)]
                rw, status, ow, ew = front_worker_call(stable_worker, work, wargs)
                if rw != 0 or status != 0 or not out_c.is_file():
                    print("FAIL resident arena stability request %d: rc=%d status=%d err=%r" % (
                        i, rw, status, ew[:200]))
                    return 1
                data = out_c.read_bytes()
                if first_bytes is None:
                    first_bytes = data
                elif data != first_bytes:
                    print("FAIL resident arena stability output changed on request %d" % i)
                    return 1
            proc_rc = stable_worker.wait(timeout=15)
            if proc_rc != 0:
                print("FAIL resident arena stability worker exit rc=%d" % proc_rc)
                return 1
            if not stable_trace.is_file():
                print("FAIL resident arena stability trace missing")
                return 1
            rows = [dict(re.findall(r"(\w+)=([^\s]+)", ln))
                    for ln in stable_trace.read_text(encoding="utf-8", errors="replace").splitlines()
                    if ln.startswith("[front-profile]")]
            if len(rows) != 4:
                print("FAIL resident arena stability trace rows=%d" % len(rows))
                return 1
            caps = [int(r.get("arena_capacity_bytes", 0)) for r in rows]
            peaks = [int(r.get("arena_peak_bytes", 0)) for r in rows]
            ws = [int(r.get("working_set_end_kb", 0)) for r in rows]
            pfs = [int(r.get("page_faults_total", 0)) for r in rows]
            if min(caps) <= 0 or min(peaks) <= 0:
                print("FAIL resident arena stats missing: caps=%s peaks=%s" % (caps, peaks))
                return 1
            if max(caps[1:]) > caps[1] + 8 * 1024 * 1024:
                print("FAIL resident arena capacity grew across repeated TUs: %s" % caps)
                return 1
            if max(peaks) > 2048 * 1024 * 1024 or max(peaks[1:]) > peaks[1] + 4 * 1024 * 1024:
                print("FAIL resident arena peak grew or exceeded cap: %s" % peaks)
                return 1
            if max(ws[1:]) > ws[1] + 65536:
                print("FAIL resident worker working set grew across repeated TUs: %s KB" % ws)
                return 1
            if max(pfs[1:]) > max(pfs[0], 25000):
                print("FAIL resident worker page faults did not stabilize: %s" % pfs)
                return 1
            print("ok    resident arena reuse and memory stability")
        finally:
            if stable_worker.poll() is None:
                stable_worker.kill()
                stable_worker.wait(timeout=5)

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
