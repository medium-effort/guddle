#!/usr/bin/env python3
"""Checks the background process (gpu2exe --server-start): it must give the same results as a normal
compile, notice every changed file, and never be the reason that a compile fails.

    python tests/win64/test_server.py
"""
import concurrent.futures
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import toolchain_paths

GPU2EXE = toolchain_paths.exe_path(ROOT / "build")
TESTS = pathlib.Path(__file__).resolve().parent


def run(d, *args, exe=GPU2EXE, env_extra=None):
    env = dict(os.environ)
    env.pop("GPU2EXE_SERVER", None)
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
