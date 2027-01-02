#!/usr/bin/env python3
"""Checks the background process (gpu2exe --server-start): it must give the same results as a normal
compile, notice every changed file, and never be the reason that a compile fails.

    python tests/win64/test_server.py
"""
import concurrent.futures
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths
import tool_env

GPU2EXE = toolchain_paths.exe_path(ROOT / "build")
TESTS = pathlib.Path(__file__).resolve().parent


def run(d, *args, exe=GPU2EXE, env_extra=None):
    env = dict(os.environ)
    for key in tool_env.env_names("SERVER"):
        env.pop(key, None)
    if env_extra:
        env.update(env_extra)
    r = subprocess.run([str(exe), *map(str, args)], cwd=d, capture_output=True, text=True, timeout=60, env=env)
    return r.returncode, r.stdout + r.stderr


def used_background(out):
    return "[Daemon]" in out


def exit_code(d, exe):
    return subprocess.run([str(d / exe)], cwd=d, timeout=20).returncode


def main():
    results = []
    check = lambda name, ok, detail="": results.append((name, bool(ok), str(detail)[:400]))
    # An own folder for temporary files: other compiles on this PC must not count as leftovers.
    temp = pathlib.Path(tempfile.mkdtemp(prefix="gpu2exe test "))
    os.environ["TEMP"] = os.environ["TMP"] = tempfile.tempdir = str(temp)
    run(ROOT, "--server-stop")
    before = set(temp.glob("gpu2exe_*"))
    with tempfile.TemporaryDirectory(prefix="gpu2exe server ") as t:
        d = pathlib.Path(t)
        many = d / "many"
        many.mkdir()
        for i in range(24):  # 16 files or more share precompiled headers
            (many / f"m{i}.c").write_text(f"#include <stdio.h>\n#include <string.h>\nint f{i}(char *s) {{ return (int)strlen(s) + {i} + printf(\"%d \", {i}); }}\n")
        (many / "main.c").write_text("".join(f"int f{i}(char *s);\n" for i in range(24)) + "int main(void) { return (" +
                                     " + ".join(f"f{i}(\"ab\")" for i in range(24)) + ") & 255; }\n")

        # Object files are not compared: the order of functions in them differs from run to run.
        def behaviour(tag):
            """Exit code, messages and output of a few programs built now."""
            r = []
            for name, src in [*((f, [TESTS / f"{f}.c"]) for f in ("lang", "headers", "runtime", "atomics")), ("many", sorted(many.glob("*.c")))]:
                r.append(run(d, *src, "-o", f"{tag}_{name}.exe"))
                if r[-1][0] == 0:
                    p = subprocess.run([str(d / f"{tag}_{name}.exe")], cwd=d, capture_output=True, text=True, timeout=20)
                    r.append((name, p.returncode, p.stdout))
            return r

        cold = behaviour("cold")
        rc, out = run(d, "--server-start")
        check("starts", rc == 0, out)
        check("starting twice is fine", run(d, "--server-start")[0] == 0)
        warm = [behaviour(f"warm{i}") for i in range(3)]
        check("programs behave like normally compiled ones, three times", len(cold) == 10 and all(w == cold for w in warm), (cold, warm))

        (d / "hello.c").write_text("int main(void) { return 7; }\n")
        rc, out = run(d, "--profile", "hello.c", "-o", "hello.exe")
        check("is really used", rc == 0 and used_background(out) and exit_code(d, "hello.exe") == 7, out)

        # Same size, no pause: only an exact check of the files notices these changes.
        wrong = []
        for i in range(10, 40):
            (d / "value.h").write_text(f"#define VALUE {i}\n")
            (d / "edit.c").write_text(f"#include \"value.h\"\nint main(void) {{ return VALUE + {i}; }}\n")
            rc, out = run(d, "edit.c", "-o", "edit.exe")
            if rc or exit_code(d, "edit.exe") != 2 * i:
                wrong.append((i, rc, out))
        check("notices 30 quick edits of the same size", not wrong, wrong)

        time.sleep(0.3)
        run(d, "edit.c", "-o", "edit.exe")
        st = os.stat(d / "value.h")
        (d / "value.h").write_text("#define VALUE 55\n")
        os.utime(d / "value.h", ns=(st.st_atime_ns, st.st_mtime_ns))
        run(d, "edit.c", "-o", "edit.exe")
        check("notices a change behind an old time stamp", exit_code(d, "edit.exe") == 55 + 39, exit_code(d, "edit.exe"))

        (d / "first").mkdir()
        (d / "second").mkdir()
        (d / "second" / "pick.h").write_text("#define PICK 2\n")
        (d / "pick.c").write_text("#include <pick.h>\nint main(void) { return PICK; }\n")
        picks = []
        for step in range(3):
            time.sleep(0.3)
            if step == 1:
                (d / "first" / "pick.h").write_text("#define PICK 1\n")
            if step == 2:
                (d / "first" / "pick.h").unlink()
            for _ in range(2):
                run(d, "-Ifirst", "-Isecond", "pick.c", "-o", "pick.exe")
                picks.append(exit_code(d, "pick.exe"))
        check("notices added and removed headers", picks == [2, 2, 1, 1, 2, 2], picks)

        (d / "bad.c").write_text("int main(void) { return nope; }\n")
        rc, out = run(d, "bad.c", "-o", "bad.exe")
        check("reports errors", rc == 1 and "not declared: nope" in out and not (d / "bad.exe").exists(), out)
        check("compiles right after an error", run(d, "hello.c", "-o", "h2.exe")[0] == 0 and exit_code(d, "h2.exe") == 7)
        for _ in range(100):
            rc, out = run(d, "--profile", "-c", "hello.c", "-o", "h3.obj")
            if used_background(out):
                break
            time.sleep(0.1)
        check("is back after an error", used_background(out), out)

        def one(i):
            (d / f"p{i}.c").write_text(f"int main(void) {{ return {i}; }}\n")
            return run(d, f"p{i}.c", "-o", f"p{i}.exe")[0] == 0 and exit_code(d, f"p{i}.exe") == i
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            check("eight commands at a time", all(pool.map(one, range(1, 25))))

        sub = d / "sub"
        sub.mkdir()
        (sub / "rel.c").write_text("#include \"../value.h\"\nint main(void) { return VALUE; }\n")
        rc, out = run(sub, "rel.c")
        check("uses the command's own folder", rc == 0 and exit_code(sub, "rel.exe") == 55, out)
        try:
            shutil.rmtree(sub)
            check("does not keep folders in use", True)
        except OSError as e:
            check("does not keep folders in use", False, e)

        # The process disappears in the middle of compiles: the commands must finish by themselves.
        def survive(i):
            return run(d, "-c", TESTS / "lang.c", "-o", f"s{i}.obj")
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            jobs = [pool.submit(survive, i) for i in range(6)]
            time.sleep(0.1)
            stopped = run(d, "--server-stop")
            done = [j.result() for j in jobs]
        check("commands survive when it is stopped", stopped[0] == 0 and all(r[0] == 0 for r in done) and
              all(run(d, f"s{i}.obj", "-o", f"s{i}.exe")[0] == 0 and exit_code(d, f"s{i}.exe") == 0 for i in range(6)), (stopped, done))
        rc, out = run(d, "--profile", "hello.c", "-o", "hello.exe")
        check("is not used after stopping", rc == 0 and not used_background(out), out)
        check("stopping twice is fine", run(d, "--server-stop")[0] == 0)

        # Compile-only --from-ir uses the resident server and falls back to a local process.
        layout = toolchain_paths.artifact_names()
        front_cpu = ROOT / "build" / layout["front_cpu"]
        if front_cpu.is_file():
            ir_dir = d / "from_ir"
            ir_dir.mkdir()
            (ir_dir / "simple.i").write_text("int main() { return 7; }\n", encoding="utf-8")
            bundle = ir_dir / "simple.gxir"
            fr = subprocess.run([str(front_cpu), "--cpu", "--export-all", "--ir-bundle", str(bundle),
                                 str(ir_dir / "simple.i")], cwd=str(d), capture_output=True, text=True, timeout=60)
            check("from-ir bundle builds", fr.returncode == 0 and bundle.is_file(), fr.stdout + fr.stderr)
            cold_obj = ir_dir / "cold.obj"
            rc, out = run(d, "-c", "--from-ir", str(bundle), "-o", str(cold_obj),
                          env_extra={"GPU2EXE_SERVER": "0"})
            check("from-ir works locally when server is disabled", rc == 0 and cold_obj.is_file(), out)
            auto_obj = ir_dir / "auto.obj"
            rc, out = run(d, "-c", "--from-ir", str(bundle), "-o", str(auto_obj))
            check("from-ir auto-starts server by default", rc == 0 and auto_obj.is_file(), out)
            prc, pout = run(d, "--profile", "-c", "hello.c", "-o", "auto_check.obj")
            check("auto-started server serves later compiles", prc == 0 and used_background(pout), pout)
            check("server starts for from-ir", run(d, "--server-start")[0] == 0)
            warm_obj = ir_dir / "warm.obj"
            warm2_obj = ir_dir / "warm2.obj"
            rc, out = run(d, "-c", "--from-ir", str(bundle), "-o", str(warm_obj))
            rc2, out2 = run(d, "-c", "--from-ir", str(bundle), "-o", str(warm2_obj))
            check("from-ir runs twice through server", rc == 0 and rc2 == 0 and warm_obj.is_file() and warm2_obj.is_file(),
                  out + out2)
            ir_objs = (cold_obj, auto_obj, warm_obj, warm2_obj)
            bytes_ok = all(p.is_file() for p in ir_objs) and all(
                p.read_bytes() == cold_obj.read_bytes() for p in ir_objs[1:])
            check("from-ir local and server objects are byte-identical", bytes_ok,
                  [(p.name, p.stat().st_size if p.is_file() else -1) for p in ir_objs])
            prog_ok = True
            detail = ""
            for tag, obj in (("cold", cold_obj), ("auto", auto_obj), ("warm", warm_obj), ("warm2", warm2_obj)):
                exe = ir_dir / f"{tag}.exe"
                lrc, lout = run(d, str(obj), "-o", str(exe))
                if lrc != 0 or not exe.is_file():
                    prog_ok = False
                    detail += f"{tag} link rc={lrc} {lout}\n"
                    continue
                rrc = exit_code(ir_dir, f"{tag}.exe")
                if rrc != 7:
                    prog_ok = False
                    detail += f"{tag} run rc={rrc}\n"
            check("from-ir local and server objects behave identically", prog_ok, detail)
            rc, out = run(d, "hello.c", "-o", "pre_ir.exe")
            rc2, out2 = run(d, "-c", "--from-ir", str(bundle), "-o", str(ir_dir / "after_normal.obj"))
            check("from-ir works after a normal server compile", rc == 0 and rc2 == 0 and (ir_dir / "after_normal.obj").is_file(),
                  out + out2)
            check("server stops for from-ir fallback", run(d, "--server-stop")[0] == 0)
            fb_obj = ir_dir / "fallback.obj"
            rc, out = run(d, "-c", "--from-ir", str(bundle), "-o", str(fb_obj),
                          env_extra={"GPU2EXE_SERVER": "0"})
            check("from-ir falls back locally when disabled and stopped", rc == 0 and fb_obj.is_file(), out)
            prc, pout = run(d, "--profile", "-c", "hello.c", "-o", "local_check.obj")
            check("disabled from-ir leaves server stopped", prc == 0 and not used_background(pout), pout)

            # Phase 2 batch compile-only manifest and per-item status output.
            (ir_dir / "two.i").write_text("int main() { return 9; }\n", encoding="utf-8")
            bundle2 = ir_dir / "two.gxir"
            fr2 = subprocess.run([str(front_cpu), "--cpu", "--export-all", "--ir-bundle", str(bundle2),
                                  str(ir_dir / "two.i")], cwd=str(d), capture_output=True, text=True, timeout=60)
            check("from-ir second bundle builds", fr2.returncode == 0 and bundle2.is_file(), fr2.stdout + fr2.stderr)

            def write_ir_manifest(path, items):
                lines = ["GXIRLIST1"]
                for idx, obj, bun in items:
                    lines.append(f"{idx}\t{obj}\t{bun}")
                path.write_text("\n".join(lines) + "\n", encoding="utf-8")

            def read_ir_status(path):
                if not path.is_file():
                    return []
                return [line.split("\t") for line in path.read_text(encoding="utf-8").splitlines() if line]

            batch_local = ir_dir / "batch_local"
            batch_local.mkdir()
            local_obj0 = batch_local / "zero.obj"
            local_obj1 = batch_local / "one.obj"
            local_manifest = ir_dir / "list_local.tsv"
            local_status = ir_dir / "status_local.tsv"
            write_ir_manifest(local_manifest, [(0, local_obj0, bundle), (1, local_obj1, bundle2)])
            rc, out = run(d, "-c", "--from-ir-list", local_manifest, "--from-ir-status", local_status,
                          env_extra={"GPU2EXE_SERVER": "0"})
            slines = read_ir_status(local_status)
            check("from-ir-list local batch writes objects and ok status lines",
                  rc == 0 and local_obj0.is_file() and local_obj1.is_file() and len(slines) == 2
                  and all(len(fields) == 4 for fields in slines)
                  and [fields[0] for fields in slines] == ["0", "1"]
                  and [fields[1] for fields in slines] == ["ok", "ok"]
                  and all(fields[2].isdigit() for fields in slines)
                  and pathlib.Path(slines[0][3]).resolve() == local_obj0.resolve()
                  and pathlib.Path(slines[1][3]).resolve() == local_obj1.resolve(),
                  (rc, out, slines))
            check("from-ir-list local object matches single local object",
                  local_obj0.is_file() and local_obj0.read_bytes() == cold_obj.read_bytes(),
                  [(p.name, p.stat().st_size if p.is_file() else -1) for p in (local_obj0, cold_obj)])
            batch_ok = True
            batch_detail = ""
            for name, obj, want in (("zero", local_obj0, 7), ("one", local_obj1, 9)):
                exe = batch_local / f"{name}.exe"
                lrc, lout = run(d, str(obj), "-o", str(exe))
                if lrc != 0 or not exe.is_file() or exit_code(batch_local, f"{name}.exe") != want:
                    batch_ok = False
                    batch_detail += f"{name} link={lrc} {lout}\n"
            check("from-ir-list local batch objects behave like single objects", batch_ok, batch_detail)

            batch_srv = ir_dir / "batch_srv"
            batch_srv.mkdir()
            srv_obj0 = batch_srv / "zero.obj"
            srv_obj1 = batch_srv / "one.obj"
            srv_manifest = ir_dir / "list_srv.tsv"
            srv_status = ir_dir / "status_srv.tsv"
            write_ir_manifest(srv_manifest, [(0, srv_obj0, bundle), (1, srv_obj1, bundle2)])
            rc, out = run(d, "-c", "--from-ir-list", srv_manifest, "--from-ir-status", srv_status)
            slines = read_ir_status(srv_status)
            check("from-ir-list auto-starts server and reports ok statuses",
                  rc == 0 and srv_obj0.is_file() and srv_obj1.is_file() and len(slines) == 2
                  and [fields[1] for fields in slines] == ["ok", "ok"], (rc, out, slines))
            prc, pout = run(d, "--profile", "-c", "hello.c", "-o", "batch_auto_check.obj")
            check("from-ir-list auto-started server serves later compiles",
                  prc == 0 and used_background(pout), pout)
            check("from-ir-list server objects are byte-identical to local",
                  srv_obj0.is_file() and srv_obj1.is_file()
                  and srv_obj0.read_bytes() == local_obj0.read_bytes()
                  and srv_obj1.read_bytes() == local_obj1.read_bytes(),
                  [(p.name, p.stat().st_size if p.is_file() else -1)
                   for p in (srv_obj0, srv_obj1, local_obj0, local_obj1)])
            check("server stops after from-ir-list", run(d, "--server-stop")[0] == 0)

            bad_bundle = ir_dir / "bad.gxir"
            bad_bundle.write_bytes(b"not-a-gxir-bundle")
            bad_dir = ir_dir / "batch_bad"
            bad_dir.mkdir()
            bad_obj0 = bad_dir / "zero.obj"
            bad_obj1 = bad_dir / "bad.obj"
            bad_obj2 = bad_dir / "two.obj"
            bad_manifest = ir_dir / "list_bad.tsv"
            bad_status = ir_dir / "status_bad.tsv"
            write_ir_manifest(bad_manifest, [(0, bad_obj0, bundle), (1, bad_obj1, bad_bundle),
                                             (2, bad_obj2, bundle2)])
            rc, out = run(d, "-c", "--from-ir-list", bad_manifest, "--from-ir-status", bad_status,
                          env_extra={"GPU2EXE_SERVER": "0"})
            blines = read_ir_status(bad_status)
            check("from-ir-list isolates bad bundle and continues",
                  rc != 0 and len(blines) == 3
                  and [fields[0] for fields in blines] == ["0", "1", "2"]
                  and [fields[1] for fields in blines] == ["ok", "fail", "ok"]
                  and bad_obj0.is_file() and not bad_obj1.exists() and bad_obj2.is_file(),
                  (rc, out, blines))

            rc, out = run(d, "-c", "--from-ir-list", local_manifest)
            check("from-ir-list requires a status path", rc != 0 and "requires --from-ir-status" in out, out)
            rc, out = run(d, "-c", "--from-ir-list", local_manifest, "--from-ir-status", local_status,
                          "-o", str(batch_local / "blocked.obj"))
            check("from-ir-list rejects output/link options", rc != 0 and "compile-only" in out, out)

            # Server-side cross-client micro-batching: concurrent single-TU --from-ir requests.
            def make_bundle(name, value):
                src = ir_dir / (name + ".i")
                src.write_text(f"int main() {{ return {value}; }}\n", encoding="utf-8")
                bun = ir_dir / (name + ".gxir")
                fr = subprocess.run([str(front_cpu), "--cpu", "--export-all", "--ir-bundle", str(bun),
                                     str(src)], cwd=str(d), capture_output=True, text=True, timeout=60)
                return bun, fr

            mb_bundles = []
            mb_build_ok = True
            for value in range(11, 17):
                bun, fr = make_bundle(f"mb{value}", value)
                if fr.returncode != 0 or not bun.is_file():
                    mb_build_ok = False
                mb_bundles.append((bun, value))
            check("microbatch bundles build", mb_build_ok, "")

            def concurrent_from_ir(specs):
                def one(item):
                    bun, obj = item
                    return run(d, "-c", "--from-ir", str(bun), "-o", str(obj))
                with concurrent.futures.ThreadPoolExecutor(max_workers=len(specs)) as pool:
                    return list(pool.map(one, specs))

            def check_mb_objects(specs, results, expected_returns, compare_local=None):
                ok = True
                detail = []
                for i, ((bun, obj), (rc, out)) in enumerate(zip(specs, results)):
                    want = expected_returns[i]
                    if rc != 0 or not obj.is_file():
                        ok = False
                        detail.append((i, rc, out))
                        continue
                    if compare_local and i in compare_local:
                        if obj.read_bytes() != compare_local[i]:
                            ok = False
                            detail.append((i, "bytes"))
                    exe = obj.with_suffix(".exe")
                    lrc, lout = run(d, str(obj), "-o", str(exe))
                    if lrc != 0 or not exe.is_file():
                        ok = False
                        detail.append((i, "link", lrc, lout))
                        continue
                    rrc = subprocess.run([str(exe)], cwd=d, timeout=20).returncode
                    if rrc != want:
                        ok = False
                        detail.append((i, "run", rrc, want))
                return ok, detail

            # Flag-configured server, 8 concurrent single-TU requests.
            run(d, "--server-stop")
            check("microbatch server starts with flag",
                  run(d, "--server-start", "--server-microbatch-ms", "500")[0] == 0)
            mb_dir = ir_dir / "microbatch"
            mb_dir.mkdir()
            mb_specs = [(bundle, mb_dir / "mb7.obj"), (bundle2, mb_dir / "mb9.obj")]
            mb_wants = [7, 9]
            for bun, value in mb_bundles:
                mb_specs.append((bun, mb_dir / f"mb{value}.obj"))
                mb_wants.append(value)
            mb_res = concurrent_from_ir(mb_specs)
            local_bytes = {0: local_obj0.read_bytes() if local_obj0.is_file() else b"",
                           1: local_obj1.read_bytes() if local_obj1.is_file() else b""}
            ok, detail = check_mb_objects(mb_specs, mb_res, mb_wants, local_bytes)
            check("server microbatch handles 8 concurrent from-ir clients", ok, detail)
            check("microbatch server stops cleanly", run(d, "--server-stop")[0] == 0)

            # Env-configured server with a positive window, 4 concurrent requests.
            check("microbatch server starts with env window",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "300"})[0] == 0)
            mb_env_dir = ir_dir / "microbatch_env"
            mb_env_dir.mkdir()
            env_specs = [(bundle, mb_env_dir / "e7a.obj"), (bundle2, mb_env_dir / "e9a.obj"),
                         (bundle, mb_env_dir / "e7b.obj"), (bundle2, mb_env_dir / "e9b.obj")]
            env_res = concurrent_from_ir(env_specs)
            env_local = {0: local_obj0.read_bytes() if local_obj0.is_file() else b"",
                         1: local_obj1.read_bytes() if local_obj1.is_file() else b"",
                         2: local_obj0.read_bytes() if local_obj0.is_file() else b"",
                         3: local_obj1.read_bytes() if local_obj1.is_file() else b""}
            ok, detail = check_mb_objects(env_specs, env_res, [7, 9, 7, 9], env_local)
            check("server microbatch env window serves concurrent clients", ok, detail)
            check("microbatch env server stops cleanly", run(d, "--server-stop")[0] == 0)

            # Env disable (0) still serves concurrent clients.
            check("microbatch server starts with env disabled",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0"})[0] == 0)
            mb_off_dir = ir_dir / "microbatch_off"
            mb_off_dir.mkdir()
            off_specs = [(bundle, mb_off_dir / "o7a.obj"), (bundle2, mb_off_dir / "o9a.obj"),
                         (bundle, mb_off_dir / "o7b.obj"), (bundle2, mb_off_dir / "o9b.obj")]
            off_res = concurrent_from_ir(off_specs)
            ok, detail = check_mb_objects(off_specs, off_res, [7, 9, 7, 9], env_local)
            check("server microbatch disabled env=0 handles concurrent clients", ok, detail)
            check("microbatch disabled server stops cleanly", run(d, "--server-stop")[0] == 0)

            # One bad bundle in a concurrent group must not poison the good clients.
            mb_bad_dir = ir_dir / "microbatch_bad"
            mb_bad_dir.mkdir()
            bad_obj_good1 = mb_bad_dir / "good1.obj"
            bad_obj_bad = mb_bad_dir / "bad.obj"
            bad_obj_good2 = mb_bad_dir / "good2.obj"
            bad_obj_good3 = mb_bad_dir / "good3.obj"
            check("microbatch server starts for bad-bundle isolation",
                  run(d, "--server-start", "--server-microbatch-ms", "500")[0] == 0)
            bad_specs = [(bundle, bad_obj_good1), (bad_bundle, bad_obj_bad),
                         (bundle2, bad_obj_good2), (bundle, bad_obj_good3)]
            bad_res = concurrent_from_ir(bad_specs)
            bad_ok = (bad_res[0][0] == 0 and bad_obj_good1.is_file()
                      and bad_res[1][0] != 0 and not bad_obj_bad.exists()
                      and bad_res[2][0] == 0 and bad_obj_good2.is_file()
                      and bad_res[3][0] == 0 and bad_obj_good3.is_file())
            check("server microbatch isolates one bad bundle per client", bad_ok, (bad_res,))
            check("microbatch isolation server stops cleanly", run(d, "--server-stop")[0] == 0)

            # Resident-server COMDAT function memoization (host memory, enabled by default).
            memo_dir = ir_dir / "comdat_memo"
            memo_dir.mkdir()

            def make_memo_bundle(tag, tail, extra_prefix=False):
                src = ir_dir / f"{tag}.i"
                prefix = "int memo_prefix(int x) { return x + 100; }\n" if extra_prefix else ""
                src.write_text(
                    prefix
                    + "inline int memo_helper(int x) { return x + 1; }\n"
                    + f"inline int memo_shared(int x) {{ return memo_helper(x) + {tail}; }}\n"
                    + "int memo_entry(int x) { return memo_shared(x); }\n",
                    encoding="utf-8",
                )
                bun = ir_dir / f"{tag}.gxir"
                fr = subprocess.run(
                    [str(front_cpu), "--cpu", "--export-all", "--ir-bundle", str(bun), str(src)],
                    cwd=str(d), capture_output=True, text=True, timeout=60)
                return bun, fr

            memo_a, memo_fa = make_memo_bundle("memo_a", 2)
            memo_b, memo_fb = make_memo_bundle("memo_b", 2, extra_prefix=True)
            memo_mut, memo_fm = make_memo_bundle("memo_mut", 6)
            memo_main_src = ir_dir / "memo_main.i"
            memo_main_src.write_text("int memo_entry(int x);\nint main() { return memo_entry(4); }\n",
                                     encoding="utf-8")
            memo_main = ir_dir / "memo_main.gxir"
            memo_fmain = subprocess.run(
                [str(front_cpu), "--cpu", "--export-all", "--ir-bundle", str(memo_main), str(memo_main_src)],
                cwd=str(d), capture_output=True, text=True, timeout=60)
            check("comdat memo bundles build",
                  all(fr.returncode == 0 for fr in (memo_fa, memo_fb, memo_fm, memo_fmain))
                  and all(p.is_file() for p in (memo_a, memo_b, memo_mut, memo_main)),
                  (memo_fa.stderr[:200], memo_fb.stderr[:200], memo_fm.stderr[:200], memo_fmain.stderr[:200]))

            local_dir = memo_dir / "local"
            local_dir.mkdir()
            local_a = local_dir / "a.obj"
            local_b = local_dir / "b.obj"
            local_mut = local_dir / "mut.obj"
            local_main = local_dir / "main.obj"
            local_results = []
            for bun, obj in ((memo_a, local_a), (memo_b, local_b), (memo_mut, local_mut), (memo_main, local_main)):
                rc, out = run(d, "-c", "--from-ir", str(bun), "-o", str(obj),
                              env_extra={"GPU2EXE_SERVER": "0", "GPU2EXE_COMDAT_MEMO": "0"})
                local_results.append((rc, out))
            check("comdat memo local baseline builds",
                  all(r[0] == 0 and obj.is_file()
                      for r, obj in zip(local_results, (local_a, local_b, local_mut, local_main))),
                  local_results)

            def memo_counts(out):
                m = re.search(r"\[comdat-memo\] hits=(\d+) misses=(\d+) inserts=(\d+) evictions=(\d+) "
                              r"entries=(\d+) bytes=(\d+)", out)
                return tuple(int(x) for x in m.groups()) if m else None

            def link_and_run(objs, want):
                if isinstance(objs, (str, pathlib.Path)):
                    objs = [pathlib.Path(objs)]
                else:
                    objs = [pathlib.Path(x) for x in objs]
                exe = objs[0].with_suffix(".exe")
                lrc, lout = run(d, *[str(o) for o in objs], "-o", str(exe))
                if lrc != 0 or not exe.is_file():
                    return False, ("link", lrc, lout)
                rrc = subprocess.run([str(exe)], cwd=d, timeout=20).returncode
                return rrc == want, ("run", rrc, want)

            run(d, "--server-stop")
            check("comdat memo server starts",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0",
                                                       "GPU2EXE_COMDAT_MEMO_STATS": "1"})[0] == 0)
            srv_a = memo_dir / "srv_a.obj"
            srv_b = memo_dir / "srv_b.obj"
            srv_mut = memo_dir / "srv_mut.obj"
            rc_a, out_a = run(d, "-c", "--from-ir", str(memo_a), "-o", str(srv_a))
            counts_a = memo_counts(out_a)
            rc_b, out_b = run(d, "-c", "--from-ir", str(memo_b), "-o", str(srv_b))
            counts_b = memo_counts(out_b)
            rc_mut, out_mut = run(d, "-c", "--from-ir", str(memo_mut), "-o", str(srv_mut))
            counts_mut = memo_counts(out_mut)
            check("comdat memo first compile populates cache",
                  rc_a == 0 and srv_a.is_file() and counts_a is not None
                  and counts_a[0] == 0 and counts_a[1] >= 2 and counts_a[2] >= 2,
                  (rc_a, out_a, counts_a))
            check("comdat memo second bundle hits and matches uncached bytes",
                  rc_b == 0 and srv_b.is_file() and counts_b is not None
                  and counts_b[0] >= 2 and counts_b[1] == 0
                  and local_b.is_file() and srv_b.read_bytes() == local_b.read_bytes(),
                  (rc_b, out_b, counts_b))
            ok_link_b, detail_b = link_and_run([srv_b, local_main], 7)
            check("comdat memo hit object links and runs", ok_link_b, detail_b)
            check("comdat memo mutated body misses and compiles fresh",
                  rc_mut == 0 and srv_mut.is_file() and counts_mut is not None
                  and counts_mut[1] >= 1 and counts_mut[2] >= 1
                  and local_mut.is_file() and srv_mut.read_bytes() == local_mut.read_bytes(),
                  (rc_mut, out_mut, counts_mut))
            ok_link_mut, detail_mut = link_and_run([srv_mut, local_main], 11)
            check("comdat memo mutated object links and runs", ok_link_mut, detail_mut)
            check("comdat memo server stops cleanly", run(d, "--server-stop")[0] == 0)

            check("comdat memo restart server starts",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0",
                                                       "GPU2EXE_COMDAT_MEMO_STATS": "1"})[0] == 0)
            srv_b2 = memo_dir / "srv_b_after_stop.obj"
            rc_b2, out_b2 = run(d, "-c", "--from-ir", str(memo_b), "-o", str(srv_b2))
            counts_b2 = memo_counts(out_b2)
            check("comdat memo clears on server stop",
                  rc_b2 == 0 and srv_b2.is_file() and counts_b2 is not None
                  and counts_b2[0] == 0 and counts_b2[2] >= 2
                  and local_b.is_file() and srv_b2.read_bytes() == local_b.read_bytes(),
                  (rc_b2, out_b2, counts_b2))
            check("comdat memo restart server stops cleanly", run(d, "--server-stop")[0] == 0)

            # Startup-scoped config changes must replace the running server instead of being ignored.
            check("config change server starts with stats",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0",
                                                       "GPU2EXE_COMDAT_MEMO_STATS": "1"})[0] == 0)
            old_cfg_obj = memo_dir / "old_cfg.obj"
            rc_oc, out_oc = run(d, "-c", "--from-ir", str(memo_a), "-o", str(old_cfg_obj))
            check("config change old server reports stats",
                  rc_oc == 0 and old_cfg_obj.is_file() and memo_counts(out_oc) is not None, out_oc)
            check("config change replacement server starts",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0"})[0] == 0)
            new_cfg_obj = memo_dir / "new_cfg.obj"
            rc_nc, out_nc = run(d, "-c", "--from-ir", str(memo_b), "-o", str(new_cfg_obj))
            check("config change replaces existing server",
                  rc_nc == 0 and new_cfg_obj.is_file() and "[comdat-memo]" not in out_nc, out_nc)
            check("config change server stops cleanly", run(d, "--server-stop")[0] == 0)

            check("comdat memo disabled server starts",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0",
                                                       "GPU2EXE_COMDAT_MEMO": "0",
                                                       "GPU2EXE_COMDAT_MEMO_STATS": "1"})[0] == 0)
            off_a = memo_dir / "off_a.obj"
            off_b = memo_dir / "off_b.obj"
            rc_oa, out_oa = run(d, "-c", "--from-ir", str(memo_a), "-o", str(off_a))
            rc_ob, out_ob = run(d, "-c", "--from-ir", str(memo_b), "-o", str(off_b))
            check("comdat memo env=0 bypasses cache",
                  rc_oa == 0 and rc_ob == 0 and off_a.is_file() and off_b.is_file()
                  and memo_counts(out_oa) is None and memo_counts(out_ob) is None
                  and local_a.is_file() and off_a.read_bytes() == local_a.read_bytes()
                  and local_b.is_file() and off_b.read_bytes() == local_b.read_bytes(),
                  (rc_oa, out_oa, rc_ob, out_ob))
            check("comdat memo disabled server stops cleanly", run(d, "--server-stop")[0] == 0)

            # A client that explicitly requests a different server_start value
            # forces a server restart with the client's environment.
            check("comdat memo mismatch test server starts",
                  run(d, "--server-start", env_extra={"GPU2EXE_SERVER_MICROBATCH_MS": "0",
                                                       "GPU2EXE_COMDAT_MEMO_STATS": "0"})[0] == 0)
            mismatch_obj = memo_dir / "mismatch_stats.obj"
            rc_mm, out_mm = run(d, "-c", "--from-ir", str(memo_a), "-o", str(mismatch_obj),
                                env_extra={"GPU2EXE_COMDAT_MEMO_STATS": "1"})
            check("server_start env mismatch restarts server with client config",
                  rc_mm == 0 and mismatch_obj.is_file() and memo_counts(out_mm) is not None,
                  (rc_mm, out_mm))
            check("mismatch-restarted server stops cleanly", run(d, "--server-stop")[0] == 0)

            # Concurrent group reuses one COMDAT within a single wave and keeps byte parity.
            check("comdat memo microbatch server starts",
                  run(d, "--server-start", "--server-microbatch-ms", "500")[0] == 0)
            grp_a = memo_dir / "group_a.obj"
            grp_b = memo_dir / "group_b.obj"
            grp_res = concurrent_from_ir([(memo_a, grp_a), (memo_b, grp_b)])
            check("comdat memo microbatch preserves COMDAT bytes",
                  grp_res[0][0] == 0 and grp_res[1][0] == 0
                  and grp_a.is_file() and grp_b.is_file()
                  and local_a.is_file() and local_b.is_file()
                  and grp_a.read_bytes() == local_a.read_bytes()
                  and grp_b.read_bytes() == local_b.read_bytes(),
                  grp_res)
            ok_ga, detail_ga = link_and_run([grp_a, local_main], 7)
            ok_gb, detail_gb = link_and_run([grp_b, local_main], 7)
            check("comdat memo microbatch objects link and run", ok_ga and ok_gb, (detail_ga, detail_gb))
            check("comdat memo microbatch server stops cleanly", run(d, "--server-stop")[0] == 0)
    check("temporary files are removed", not set(temp.glob("gpu2exe_*")) - before, set(temp.glob("gpu2exe_*")) - before)
    shutil.rmtree(temp, ignore_errors=True)

    failed = 0
    for name, ok, detail in results:
        print(f"ok      {name}" if ok else f"FAILED  {name}\n        {detail}")
        failed += not ok
    print(f"{len(results) - failed} of {len(results)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
