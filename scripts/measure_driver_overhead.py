#!/usr/bin/env python3
"""Measure Python compiler_driver overhead vs the native gpu2exe_driver scaffold.

Isolates driver cost from compiler work with fake gpu2exe/front/cl tools (each trial
is one SCons-style per-TU driver invocation):

  wall                = parent-observed driver process lifetime
  record.seconds.total= time inside compile_tu (stops before append_record)
  child_seconds       = sum(preprocess, front, gpu2exe, cl) reported by the driver
  startup_teardown    = wall - record.seconds.total
                        (interpreter startup/imports, arg parse, tool discovery,
                         state append, temp cleanup, process exit)
  compile_overhead    = record.seconds.total - child_seconds
                        (tool spawn glue, file checks, temp dir, JSON state build)

Also measures the warm object-cache hit path (second invocation, route cached_obj),
microbenchmarks Python SHA-256/copy/append_record/subprocess spawn, and an import
breakdown via `python -X importtime`.

Usage (wrap with scripts/measure_driver_overhead.ps1 for the perf guard):

  python scripts/measure_driver_overhead.py --trials 15 --out result.json

No repository files are modified. Work files live under --work-dir (default: a fresh
temporary directory that is removed unless --keep is given).
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import pathlib
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]

FAKE_TOOL = r'''import os
import pathlib
import struct
import sys


def write_coff(path, empty=False, bad_magic=False):
    machine = 0x14C if bad_magic else 0x8664
    raw = b"\0\0\0\0"
    symbols = 0 if empty else 1
    symptr = 20 + 40 + len(raw) if symbols else 0
    header = struct.pack("<HHIIIHH", machine, 1, 0, symptr, symbols, 0, 0)
    section = bytearray(40)
    section[0:5] = b".data"
    struct.pack_into("<I", section, 16, len(raw))
    struct.pack_into("<I", section, 20, 60)
    struct.pack_into("<I", section, 36, 0xC0000040)
    data = header + bytes(section) + raw
    if symbols:
        data += b"sym\0\0\0\0\0" + struct.pack("<IhHBB", 0, 1, 0, 2, 0) + b"\0\0\0\0"
    pathlib.Path(path).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(path).write_bytes(data)


def main():
    name = pathlib.Path(sys.argv[0]).stem
    argv = sys.argv[1:]
    if name == "gpu2exe":
        out = None
        if "-o" in argv:
            out = argv[argv.index("-o") + 1]
        outdir = None
        if "--outdir" in argv:
            outdir = argv[argv.index("--outdir") + 1]
        if out is None and outdir is not None:
            inputs = [a for a in argv if a.lower().endswith((".c", ".cpp", ".cc", ".cxx"))]
            for inp in inputs:
                write_coff(pathlib.Path(outdir) / (pathlib.Path(inp.replace("\\", "/")).stem + ".o"))
            return 0
        if out is None:
            return 2
        write_coff(out)
        return 0
    if name in ("front", "front_gpu"):
        if "--ir-bundle" in argv:
            bundle = argv[argv.index("--ir-bundle") + 1]
            pathlib.Path(bundle).write_bytes(b"GXIRBND1" + b"x" * 32)
            return 0
        if "--all" in argv:
            pathlib.Path(argv[-1]).write_text("int fake_translated;\n", encoding="utf-8")
            return 0
        return 0
    if name == "cl":
        if "/P" in argv:
            out = None
            for arg in argv:
                if arg.startswith("/Fi"):
                    out = arg[3:]
            if out is None:
                return 2
            pathlib.Path(out).parent.mkdir(parents=True, exist_ok=True)
            text = ""
            for marker in [m for m in os.environ.get("FAKE_TOOL_PRE_MARKERS", "").split(";") if m]:
                text += '#line 1 "%s"\n' % marker
            text += '#line 1 "fake.i"\nint fake_preprocessed;\n'
            pathlib.Path(out).write_text(text, encoding="utf-8")
            return 0
        out = None
        for arg in argv:
            if arg.startswith("/Fo"):
                out = arg[3:]
        if out is None:
            return 0
        write_coff(out)
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
'''


def stats(values):
    if not values:
        return {}
    ordered = sorted(values)
    return {
        "n": len(values),
        "mean": round(statistics.fmean(values), 4),
        "median": round(statistics.median(values), 4),
        "min": round(ordered[0], 4),
        "p90": round(ordered[min(len(ordered) - 1, int(len(ordered) * 0.9))], 4),
        "max": round(ordered[-1], 4),
    }


def read_last_record(state_path):
    if not pathlib.Path(state_path).is_file():
        return {}
    lines = [ln for ln in pathlib.Path(state_path).read_text(encoding="utf-8").splitlines() if ln.strip()]
    if not lines:
        return {}
    try:
        return json.loads(lines[-1])
    except ValueError:
        return {}


def read_records(state_path):
    if not pathlib.Path(state_path).is_file():
        return []
    out = []
    for ln in pathlib.Path(state_path).read_text(encoding="utf-8").splitlines():
        ln = ln.strip()
        if not ln:
            continue
        try:
            out.append(json.loads(ln))
        except ValueError:
            pass
    return out


def child_sum(record):
    seconds = record.get("seconds") or {}
    total = 0.0
    for key in ("preprocess", "front", "gpu2exe", "cl"):
        try:
            total += float(seconds.get(key, 0.0))
        except (TypeError, ValueError):
            pass
    return total


class Bench:
    def __init__(self, base, args):
        self.base = base
        self.args = args
        self.tools = base / "tools"
        self.tools.mkdir(parents=True, exist_ok=True)
        self.tool_paths = {}
        for name in ("gpu2exe", "front", "front_gpu", "cl"):
            path = self.tools / (name + ".py")
            path.write_text(FAKE_TOOL, encoding="utf-8")
            self.tool_paths[name] = path
        self.results = {"scenarios": {}, "micro": {}, "env": {}}

    def make_padded_tools(self, tag, sizes):
        """Fake .py tools padded to approximate real binary sizes for fingerprint hashing."""
        directory = self.base / ("tools_" + tag)
        directory.mkdir(parents=True, exist_ok=True)
        paths = {}
        for name in ("gpu2exe", "front", "front_gpu", "cl"):
            path = directory / (name + ".py")
            target = sizes.get(name, 1024)
            text = FAKE_TOOL
            if target > len(text):
                pad = target - len(text)
                text += "\n# " + ("x" * max(0, pad - 4)) + "\n"
            path.write_text(text, encoding="utf-8")
            paths[name] = path
        return paths

    def make_header_deps(self, scenario, count, bytes_each):
        headers = []
        header_dir = scenario / "include"
        header_dir.mkdir(parents=True, exist_ok=True)
        for i in range(count):
            path = header_dir / ("dep_%02d.hpp" % i)
            line = "// synthetic dependency %d\n" % i
            body = (line * ((bytes_each // max(1, len(line))) + 1))[:bytes_each]
            path.write_text(body, encoding="utf-8")
            headers.append(str(path))
        return headers

    def env(self, scenario_dir, extra=None):
        env = dict(os.environ)
        for key in ("GPU2EXE", "GPU2EXE_EXE", "GPU2EXE_FRONT", "GPU2EXE_FRONT_EXE",
                    "GPU2EXE_CL", "GPU2EXE_CL_EXE", "GPU2EXE_DRIVER_STATE", "GPU2EXE_STATE_FILE",
                    "CPU_O2_TUS", "GPU2EXE_CPU_O2_TUS", "GPU2EXE_GUARD_HELD",
                    "GPU2EXE_OBJ_CACHE", "GPU2EXE_OBJ_CACHE_LIMIT_MB", "GPU2EXE_OBJ_CACHE_LIMIT_BYTES",
                    "GPU2EXE_DRIVER", "GPU2EXE_FRONT_CPU", "GPU2EXE_DRIVER_PROFILE",
                    "GPU2EXE_DRIVER_PROFILE_PCH"):
            env.pop(key, None)
        tmp = scenario_dir / "tmp"
        tmp.mkdir(parents=True, exist_ok=True)
        env["TEMP"] = str(tmp)
        env["TMP"] = str(tmp)
        env["PYTHONIOENCODING"] = "utf-8"
        env["GPU2EXE_PYTHON"] = sys.executable
        if extra:
            env.update(extra)
        return env

    def make_scenario(self, name, source_name="foo.cpp"):
        scenario = self.base / name
        src_dir = scenario / "src"
        out_dir = scenario / "out"
        src_dir.mkdir(parents=True, exist_ok=True)
        out_dir.mkdir(parents=True, exist_ok=True)
        (scenario / "work").mkdir(parents=True, exist_ok=True)
        source = src_dir / source_name
        if source_name.endswith((".cpp", ".cc", ".cxx")):
            source.write_text("int foo() { return 1; }\n", encoding="utf-8")
        else:
            source.write_text("int foo(void) { return 1; }\n", encoding="utf-8")
        return scenario, source, out_dir / (pathlib.Path(source_name).stem + ".obj")

    def driver_cmd(self, driver, scenario, source, obj, state, driver_opts, cl_args,
                   tools=None):
        tools = tools or self.tool_paths
        if driver == "python":
            cmd = [sys.executable, str(self.args.python_driver)]
        else:
            cmd = [str(self.args.native_driver)]
        cmd += [
            "--gpu2exe", str(tools["gpu2exe"]),
            "--front", str(tools["front"]),
            "--front-gpu", str(tools["front_gpu"]),
            "--cl", str(tools["cl"]),
            "--work-dir", str(scenario / "work"),
            "--state-file", str(state),
            "--no-guard",
        ]
        if driver == "native":
            # GPU2EXE_PYTHON is read by the native driver; Python ignores it.
            pass
        cmd += list(driver_opts)
        cmd += list(cl_args)
        return cmd

    def run_driver(self, driver, scenario, source, obj, state, driver_opts, cl_args,
                   tools=None, env_extra=None):
        cmd = self.driver_cmd(driver, scenario, source, obj, state, driver_opts, cl_args,
                              tools=tools)
        env = self.env(scenario, extra=env_extra)
        if driver == "python":
            env["GPU2EXE_DRIVER"] = "python"
        else:
            env["GPU2EXE_DRIVER"] = "native"
        start = time.perf_counter()
        proc = subprocess.run(cmd, cwd=str(scenario), env=env, capture_output=True, text=True,
                              errors="replace", timeout=120)
        wall = time.perf_counter() - start
        record = read_last_record(state)
        return {
            "rc": proc.returncode,
            "wall": wall,
            "record": record,
            "stderr": proc.stderr[-400:],
        }

    def trial_series(self, scenario, source, obj, state, driver_opts, cl_args, driver, trials,
                     expect_routes=None, tools=None, env_extra=None):
        rows = []
        for idx in range(trials):
            result = self.run_driver(driver, scenario, source, obj, state, driver_opts, cl_args,
                                     tools=tools, env_extra=env_extra)
            record = result["record"]
            route = record.get("route", "")
            total = float((record.get("seconds") or {}).get("total", 0.0))
            child = child_sum(record)
            rows.append({
                "rc": result["rc"],
                "wall": result["wall"],
                "route": route,
                "record_total": total,
                "child": child,
                "startup": max(0.0, result["wall"] - total),
                "orchestration": max(0.0, total - child),
                "stderr": result["stderr"] if result["rc"] != 0 else "",
            })
            if expect_routes and route not in expect_routes:
                rows[-1]["stderr"] = (rows[-1].get("stderr") or "") + " unexpected route " + route
        return rows

    def summarize_rows(self, rows):
        good = [r for r in rows if r["rc"] == 0]
        out = {
            "invocations": len(rows),
            "ok": len(good),
            "routes": sorted(set(r["route"] for r in rows)),
            "wall_s": stats([r["wall"] for r in good]),
            "record_total_s": stats([r["record_total"] for r in good]),
            "child_s": stats([r["child"] for r in good]),
            "startup_teardown_s": stats([r["startup"] for r in good]),
            "compile_overhead_s": stats([r["orchestration"] for r in good]),
        }
        errors = sorted(set(r["stderr"] for r in rows if r["rc"] != 0 and r.get("stderr")))
        if errors:
            out["errors"] = errors[:3]
        return out

    def micro(self):
        micro = self.results["micro"]
        n = 20
        # 1. raw interpreter startup.
        vals = []
        for _ in range(n):
            t = time.perf_counter()
            subprocess.run([sys.executable, "-c", "pass"], capture_output=True)
            vals.append(time.perf_counter() - t)
        micro["python_c_pass_s"] = stats(vals)

        # 2. driver --help (startup + full imports + arg parse).
        base_env = dict(os.environ)
        base_env.pop("GPU2EXE_DRIVER", None)
        py_oracle_env = dict(base_env, GPU2EXE_DRIVER="python")
        native_env = dict(base_env, GPU2EXE_DRIVER="native")
        vals = []
        for _ in range(n):
            t = time.perf_counter()
            subprocess.run([sys.executable, str(self.args.python_driver), "--help"],
                           capture_output=True, env=py_oracle_env)
            vals.append(time.perf_counter() - t)
        micro["python_driver_help_s"] = stats(vals)

        # 2b. native driver --help (if built).
        native = pathlib.Path(self.args.native_driver)
        if native.is_file():
            vals = []
            for _ in range(n):
                t = time.perf_counter()
                subprocess.run([str(native), "--help"], capture_output=True, env=native_env)
                vals.append(time.perf_counter() - t)
            micro["native_driver_help_s"] = stats(vals)

        # 3. import breakdown.
        proc = subprocess.run([sys.executable, "-X", "importtime", str(self.args.python_driver),
                               "--help"], capture_output=True, text=True, errors="replace",
                              env=py_oracle_env)
        imports = []
        for line in proc.stderr.splitlines():
            if line.startswith("import time:"):
                body = line[len("import time:"):].strip()
                parts = [p.strip() for p in body.split("|")]
                if len(parts) == 3:
                    try:
                        imports.append((int(parts[0]), int(parts[1]), parts[2]))
                    except ValueError:
                        pass
        imports.sort(key=lambda item: -item[1])
        micro["import_top_cumulative_us"] = [
            {"self_us": s, "cumulative_us": c, "module": m} for s, c, m in imports[:15]
        ]

        # 4. SHA-256 hashing cost at representative sizes.
        hash_results = {}
        for size in (4096, 65536, 1048576, 5242880, 24 * 1024 * 1024):
            path = self.base / ("hash_%d.bin" % size)
            path.write_bytes(os.urandom(size))
            vals = []
            for _ in range(10):
                t = time.perf_counter()
                h = hashlib.sha256()
                with open(path, "rb") as f:
                    while True:
                        b = f.read(1 << 20)
                        if not b:
                            break
                        h.update(b)
                vals.append(time.perf_counter() - t)
            hash_results[str(size)] = stats(vals)
        micro["sha256_file_s"] = hash_results

        # 5. Object copy + atomic replace (warm cache restore path).
        copy_results = {}
        for size in (4096, 65536, 1048576):
            src = self.base / ("copy_src_%d.obj" % size)
            src.write_bytes(os.urandom(size))
            dst_dir = self.base / "copy_out"
            dst_dir.mkdir(exist_ok=True)
            dst = dst_dir / ("dst_%d.obj" % size)
            vals = []
            for i in range(30):
                tmp = dst_dir / (".tmp_%d_%d" % (size, i))
                t = time.perf_counter()
                shutil.copyfile(src, tmp)
                os.replace(tmp, dst)
                vals.append(time.perf_counter() - t)
            copy_results[str(size)] = stats(vals)
        micro["copy_replace_s"] = copy_results

        # 6. State JSONL append with lock (compiler_driver.append_record).
        scripts_dir = str(self.args.python_driver.parent)
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        try:
            spec = importlib.util.spec_from_file_location("_cd_measure", str(self.args.python_driver))
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            state_file = self.base / "micro_state.jsonl"
            rec = {"key": "k", "tu": "src/foo.cpp", "kind": "cpp", "obj": "out/foo.obj",
                   "route": "gpu_direct_ir", "status": "GPU_PASS", "reason": "pass",
                   "cache_hit": False, "ts": 1.0,
                   "seconds": {"total": 0.1, "gpu": 0.09, "preprocess": 0.01, "front": 0.02,
                               "gpu2exe": 0.06, "cl": 0.0}}
            t = time.perf_counter()
            for i in range(200):
                rec["key"] = "k%d" % i
                module.append_record(state_file, rec)
            vals = []
            per_call = (time.perf_counter() - t) / 200.0
            micro["append_record_s"] = {"n": 200, "per_call": round(per_call, 6),
                                        "total": round(time.perf_counter() - t, 4)}
            t = time.perf_counter()
            for _ in range(20):
                module.load_records(state_file)
            micro["load_records_200_s"] = {"n": 20,
                                           "per_call": round((time.perf_counter() - t) / 20.0, 6)}
        except Exception as exc:
            micro["append_record_error"] = str(exc)

        # 7. Fake tool process spawn baseline (Python interpreter).
        vals = []
        for _ in range(15):
            t = time.perf_counter()
            subprocess.run([sys.executable, "-c", "pass"], capture_output=True)
            vals.append(time.perf_counter() - t)
        micro["child_spawn_python_s"] = stats(vals)
        micro["disk_free_gb"] = round(shutil.disk_usage(str(self.base)).free / (1024 ** 3), 2)

    def write_real_source(self, scenario, source):
        (scenario / "src" / "dep.hpp").write_text("#define DEP_VALUE 7\n", encoding="utf-8")
        source.write_text('#include "dep.hpp"\nint foo(int x) { return x + DEP_VALUE; }\n',
                          encoding="utf-8")

    def run_multi_driver(self, driver, scenario, cl_args, state, driver_opts, tools,
                         env_extra=None):
        try:
            pathlib.Path(state).unlink()
        except OSError:
            pass
        cmd = self.driver_cmd(driver, scenario, None, None, state, driver_opts, cl_args,
                              tools=tools)
        env = self.env(scenario, extra=env_extra)
        if driver == "python":
            env["GPU2EXE_DRIVER"] = "python"
        else:
            env["GPU2EXE_DRIVER"] = "native"
        start = time.perf_counter()
        proc = subprocess.run(cmd, cwd=str(scenario), env=env, capture_output=True, text=True,
                              errors="replace", timeout=240)
        wall = time.perf_counter() - start
        return {
            "rc": proc.returncode,
            "wall": wall,
            "records": read_records(state),
            "stderr": proc.stderr[-400:],
        }

    def multi_trial_series(self, driver, scenario, cl_args, state, driver_opts, tools, trials,
                           expect_routes=None):
        rows = []
        for _ in range(trials):
            res = self.run_multi_driver(driver, scenario, cl_args, state, driver_opts, tools)
            recs = res["records"]
            error = ""
            if res["rc"] != 0:
                error = res["stderr"]
            for rec in recs:
                route = rec.get("route", "")
                if expect_routes and route not in expect_routes:
                    error += " unexpected route " + str(route)
            rows.append({
                "rc": res["rc"],
                "wall": res["wall"],
                "records": recs,
                "error": error,
            })
        return rows

    def summarize_multi_rows(self, rows):
        good = [r for r in rows if r["rc"] == 0]
        all_recs = [rec for r in good for rec in r["records"]]
        walls = [r["wall"] for r in good]
        rec_totals = [float((rec.get("seconds") or {}).get("total", 0.0)) for rec in all_recs]
        child_totals = [child_sum(rec) for rec in all_recs]
        orch = [max(0.0, t - c) for t, c in zip(rec_totals, child_totals)]
        startup = []
        for r in good:
            rt = [float((rec.get("seconds") or {}).get("total", 0.0)) for rec in r["records"]]
            startup.append(max(0.0, r["wall"] - (max(rt) if rt else 0.0)))
        out = {
            "invocations": len(rows),
            "ok": len(good),
            "total_records": len(all_recs),
            "routes": sorted(set(rec.get("route", "") for rec in all_recs)),
            "wall_s": stats(walls),
            "record_total_s": stats(rec_totals),
            "child_s": stats(child_totals),
            "startup_teardown_s": stats(startup),
            "compile_overhead_s": stats(orch),
        }
        errors = sorted(set(r.get("error", "") for r in rows if r.get("error")))
        if errors:
            out["errors"] = errors[:3]
        return out

    def write_multi_sources(self, scenario, count, pch_clusters=False):
        src_dir = scenario / "src"
        src_dir.mkdir(parents=True, exist_ok=True)
        header_a = ("struct ClusterA { int x; int y; };\n"
                    "extern int cluster_a_value;\n"
                    "int cluster_a_helper(int v);\n")
        header_b = ("struct ClusterB { double d; };\n"
                    "extern int cluster_b_value;\n"
                    "long cluster_b_helper(long v);\n")
        if pch_clusters:
            (src_dir / "cluster_a.hpp").write_text(header_a, encoding="utf-8")
            (src_dir / "cluster_b.hpp").write_text(header_b, encoding="utf-8")
        else:
            (src_dir / "dep.hpp").write_text("#define DEP_VALUE 7\n", encoding="utf-8")
        files = []
        for i in range(count):
            name = "tu%d.cpp" % i
            if pch_clusters:
                header = "cluster_a.hpp" if i % 2 == 0 else "cluster_b.hpp"
                text = '#include "%s"\nint tu%d(int x) { return x + %d; }\n' % (header, i, i + 1)
            else:
                text = ('#include "dep.hpp"\nint tu%d(int x) { return x + DEP_VALUE + %d; }\n'
                        % (i, i))
            (src_dir / name).write_text(text, encoding="utf-8")
            files.append("src/" + name)
        return files

    def run_real_multi(self, tools):
        trials = max(1, min(self.args.real_trials, self.args.trials))
        count = max(2, self.args.real_tus)
        drivers = ["python"]
        if pathlib.Path(self.args.native_driver).is_file():
            drivers.append("native")
        for driver in drivers:
            # Multi-TU cold path, cache disabled.
            scenario, _, _ = self.make_scenario("real_multi_cold_" + driver)
            sources = self.write_multi_sources(scenario, count, False)
            state = scenario / "state.jsonl"
            out_dir = scenario / "out"
            out_dir.mkdir(exist_ok=True)
            cl_args = ["/nologo", "/c", "/Fo" + str(out_dir) + "\\", "/std:c++20", "/EHsc",
                       "/MD"] + sources
            rows = self.multi_trial_series(
                driver, scenario, cl_args, state,
                ["--direct-ir", "--jobs", "2", "--no-obj-cache"], tools, trials,
                expect_routes={"gpu_direct_ir"})
            self.results["scenarios"][driver + "_multi_cpp_direct_ir_real_cold_no_cache"] = \
                self.summarize_multi_rows(rows)

            # Multi-TU warm object cache (first miss populates, following runs hit).
            scenario, _, _ = self.make_scenario("real_multi_warm_" + driver)
            sources = self.write_multi_sources(scenario, count, False)
            state = scenario / "state.jsonl"
            out_dir = scenario / "out"
            out_dir.mkdir(exist_ok=True)
            cl_args = ["/nologo", "/c", "/Fo" + str(out_dir) + "\\", "/std:c++20", "/EHsc",
                       "/MD"] + sources
            first = self.run_multi_driver(driver, scenario, cl_args, state,
                                          ["--direct-ir", "--jobs", "2"], tools)
            rows = self.multi_trial_series(
                driver, scenario, cl_args, state, ["--direct-ir", "--jobs", "2"], tools,
                trials, expect_routes={"cached_obj"})
            warm = self.summarize_multi_rows(rows)
            warm["first_miss"] = {
                "rc": first["rc"],
                "wall": round(first["wall"], 4),
                "routes": sorted(set(r.get("route", "") for r in first["records"])),
                "records": len(first["records"]),
            }
            self.results["scenarios"][driver + "_multi_cpp_direct_ir_real_warm_cache"] = warm

            # Multi-TU PCH with two header clusters: cold runs clear the PCH cache each
            # time (exercises staged parallel emit), warm runs reuse snapshots.
            scenario, _, _ = self.make_scenario("real_multi_pch_" + driver)
            sources = self.write_multi_sources(scenario, count, True)
            state = scenario / "state.jsonl"
            out_dir = scenario / "out"
            out_dir.mkdir(exist_ok=True)
            cl_args = ["/nologo", "/c", "/Fo" + str(out_dir) + "\\", "/std:c++20", "/EHsc",
                       "/MD"] + sources
            pch_cold_rows = []
            for _ in range(trials):
                shutil.rmtree(scenario / "work" / "gpu2exe_pch_cache", ignore_errors=True)
                res = self.run_multi_driver(driver, scenario, cl_args, state,
                                            ["--pch", "--jobs", "2", "--no-obj-cache"], tools)
                recs = res["records"]
                error = res["stderr"] if res["rc"] != 0 else ""
                for rec in recs:
                    if rec.get("route") not in ("gpu_cpp",):
                        error += " unexpected route " + str(rec.get("route"))
                pch_cold_rows.append({"rc": res["rc"], "wall": res["wall"], "records": recs,
                                      "error": error})
            pch_cold = self.summarize_multi_rows(pch_cold_rows)
            if pch_cold_rows and pch_cold_rows[-1]["records"]:
                last_recs = pch_cold_rows[-1]["records"]
                pch_cold["all_pch_used"] = all(r.get("pch_used") for r in last_recs)
                pch_cold["all_pch_cache_hit"] = all(r.get("pch_cache_hit") for r in last_recs)
                pch_cold["pch_anchor_count"] = len(set(r.get("pch_anchor") for r in last_recs))
            self.results["scenarios"][driver + "_multi_cpp_pch_real_cold"] = pch_cold

            rows = self.multi_trial_series(
                driver, scenario, cl_args, state, ["--pch", "--jobs", "2", "--no-obj-cache"],
                tools, trials, expect_routes={"gpu_cpp"})
            pch_warm = self.summarize_multi_rows(rows)
            if rows and rows[0]["records"]:
                recs = rows[0]["records"]
                pch_warm["all_pch_used"] = all(r.get("pch_used") for r in recs)
                pch_warm["all_pch_cache_hit"] = all(r.get("pch_cache_hit") for r in recs)
                pch_warm["sample_pch_fields"] = {
                    k: recs[0].get(k) for k in ("pch_used", "pch_cache_hit", "pch_prefix_len",
                                                "pch_anchor") if k in recs[0]
                }
            self.results["scenarios"][driver + "_multi_cpp_pch_real_warm_cache"] = pch_warm

    def run_real(self, tools):
        trials = max(1, min(self.args.real_trials, self.args.trials))
        drivers = ["python"]
        if pathlib.Path(self.args.native_driver).is_file():
            drivers.append("native")
        for driver in drivers:
            scenario, source, obj = self.make_scenario("real_cold_" + driver)
            self.write_real_source(scenario, source)
            state = scenario / "state.jsonl"
            cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc", "/MD",
                       str(source)]
            rows = self.trial_series(scenario, source, obj, state,
                                     ["--direct-ir", "--no-obj-cache"], cl_args, driver,
                                     trials, expect_routes={"gpu_direct_ir"}, tools=tools)
            self.results["scenarios"][driver + "_cpp_direct_ir_real_cold_no_cache"] = \
                self.summarize_rows(rows)

            scenario, source, obj = self.make_scenario("real_warm_" + driver)
            self.write_real_source(scenario, source)
            state = scenario / "state.jsonl"
            cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc", "/MD",
                       str(source)]
            first = self.run_driver(driver, scenario, source, obj, state, ["--direct-ir"],
                                    cl_args, tools=tools)
            first_rec = first["record"]
            rows = self.trial_series(scenario, source, obj, state, ["--direct-ir"], cl_args,
                                     driver, trials, expect_routes={"cached_obj"},
                                     tools=tools)
            warm = self.summarize_rows(rows)
            warm["first_miss"] = {
                "rc": first["rc"],
                "wall": round(first["wall"], 4),
                "route": first_rec.get("route", ""),
                "cache_hit": first_rec.get("cache_hit"),
                "record_total": float((first_rec.get("seconds") or {}).get("total", 0.0)),
            }
            if first["rc"] != 0:
                warm["first_miss"]["stderr"] = first["stderr"]
            self.results["scenarios"][driver + "_cpp_direct_ir_real_warm_cache"] = warm

    def run(self):
        trials = self.args.trials
        if self.args.real:
            build = pathlib.Path(self.args.real_build_dir)
            real_cl = self.args.real_cl or "cl.exe"
            tools = {
                "gpu2exe": build / "gpu2exe.exe",
                "front": build / "front.cpu.exe",
                "front_gpu": build / "front.exe",
                "cl": pathlib.Path(real_cl),
            }
            missing = [k for k, v in tools.items() if k != "cl" and not v.is_file()]
            if missing or not tools["cl"].is_file():
                raise RuntimeError("real tools missing: %r" % {k: str(v) for k, v in tools.items()})
            self.run_real(tools)
            self.run_real_multi(tools)
            self.micro()
            native = pathlib.Path(self.args.native_driver)
            self.results["env"] = {
                "python": sys.version.split()[0],
                "python_executable_name": pathlib.Path(sys.executable).name,
                "trials": self.args.real_trials,
                "platform": sys.platform,
                "real": True,
                "real_build_dir_name": build.name,
                "real_tus": self.args.real_tus,
                "native_driver_present": native.is_file(),
            }
            return self.results
        # Scenario 1: SCons-style per-TU C++ direct-IR cold path (cache disabled).
        scenario, source, obj = self.make_scenario("cpp_direct_ir_cold")
        state = scenario / "state.jsonl"
        cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc", "/MD",
                   "/I" + str(scenario / "src"), "/DOPT=1", str(source)]
        rows = self.trial_series(scenario, source, obj, state,
                                 ["--direct-ir", "--no-obj-cache"], cl_args, "python", trials,
                                 expect_routes={"gpu_direct_ir"})
        self.results["scenarios"]["python_cpp_direct_ir_cold_no_cache"] = self.summarize_rows(rows)

        # Scenario 2: same but warm object cache (first miss compiles, rest hit).
        scenario, source, obj = self.make_scenario("cpp_direct_ir_warm")
        state = scenario / "state.jsonl"
        cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc", "/MD",
                   "/I" + str(scenario / "src"), "/DOPT=1", str(source)]
        first = self.run_driver("python", scenario, source, obj, state, ["--direct-ir"], cl_args)
        first_rec = first["record"]
        rows = self.trial_series(scenario, source, obj, state, ["--direct-ir"], cl_args,
                                 "python", trials, expect_routes={"cached_obj"})
        warm = self.summarize_rows(rows)
        warm["first_miss"] = {
            "rc": first["rc"],
            "wall": round(first["wall"], 4),
            "route": first_rec.get("route", ""),
            "cache_hit": first_rec.get("cache_hit"),
            "record_total": float((first_rec.get("seconds") or {}).get("total", 0.0)),
        }
        self.results["scenarios"]["python_cpp_direct_ir_warm_cache"] = warm

        # Scenario 2b/2c: warm hit with padded tools approximating real binary sizes
        # (gpu2exe 23 MB, front 1 MB, cl 0.7 MB) so the per-invocation tool fingerprint
        # hashing cost is visible, with and without ~2 MB of dependency headers.
        padded_tools = self.make_padded_tools(
            "padded",
            {"gpu2exe": 23 * 1024 * 1024 + 200 * 1024, "front": 1024 * 1024,
             "front_gpu": 7 * 1024 * 1024, "cl": 700 * 1024},
        )
        for tag, with_deps in (("padded_tools", False), ("padded_tools_deps", True)):
            scenario, source, obj = self.make_scenario("cpp_direct_ir_warm_" + tag)
            state = scenario / "state.jsonl"
            cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc", "/MD",
                       "/I" + str(scenario / "src"), "/DOPT=1", str(source)]
            env_extra = None
            if with_deps:
                headers = self.make_header_deps(scenario, 4, 512 * 1024)
                env_extra = {"FAKE_TOOL_PRE_MARKERS": ";".join(headers)}
            first = self.run_driver("python", scenario, source, obj, state, ["--direct-ir"],
                                    cl_args, tools=padded_tools, env_extra=env_extra)
            first_rec = first["record"]
            rows = self.trial_series(scenario, source, obj, state, ["--direct-ir"], cl_args,
                                     "python", trials, expect_routes={"cached_obj"},
                                     tools=padded_tools, env_extra=env_extra)
            warm = self.summarize_rows(rows)
            warm["first_miss"] = {
                "rc": first["rc"],
                "wall": round(first["wall"], 4),
                "route": first_rec.get("route", ""),
                "cache_hit": first_rec.get("cache_hit"),
                "record_total": float((first_rec.get("seconds") or {}).get("total", 0.0)),
            }
            if first["rc"] != 0:
                warm["first_miss"]["stderr"] = first["stderr"]
            self.results["scenarios"]["python_cpp_direct_ir_warm_cache_" + tag] = warm

        # Scenario 3: C TU GPU path per-TU invocation (cold, no cache).
        scenario, source, obj = self.make_scenario("c_gpu_cold", "hello.c")
        state = scenario / "state.jsonl"
        cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/DHELLO=1", str(source)]
        rows = self.trial_series(scenario, source, obj, state, ["--no-obj-cache"], cl_args,
                                 "python", trials, expect_routes={"gpu_c"})
        self.results["scenarios"]["python_c_gpu_cold_no_cache"] = self.summarize_rows(rows)

        native = pathlib.Path(self.args.native_driver)
        if native.is_file():
            # Scenario 4: native C++ direct-IR cold path (no cache hook yet).
            scenario, source, obj = self.make_scenario("native_cpp_direct_ir_cold")
            state = scenario / "state.jsonl"
            cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/std:c++20", "/EHsc", "/MD",
                       "/I" + str(scenario / "src"), "/DOPT=1", str(source)]
            rows = self.trial_series(scenario, source, obj, state,
                                     ["--direct-ir", "--no-obj-cache"], cl_args, "native", trials,
                                     expect_routes={"gpu_direct_ir"})
            self.results["scenarios"]["native_cpp_direct_ir_cold_no_cache"] = self.summarize_rows(rows)

            # Scenario 5: native C TU GPU cold path.
            scenario, source, obj = self.make_scenario("native_c_gpu_cold", "hello.c")
            state = scenario / "state.jsonl"
            cl_args = ["/nologo", "/c", "/Fo" + str(obj), "/DHELLO=1", str(source)]
            rows = self.trial_series(scenario, source, obj, state, ["--no-obj-cache"], cl_args,
                                     "native", trials, expect_routes={"gpu_c"})
            self.results["scenarios"]["native_c_gpu_cold_no_cache"] = self.summarize_rows(rows)

        self.micro()
        self.results["env"] = {
            "python": sys.version.split()[0],
            "python_executable_name": pathlib.Path(sys.executable).name,
            "freethreading": False,
            "trials": trials,
            "platform": sys.platform,
            "native_driver_present": native.is_file(),
        }
        return self.results


def print_markdown(results):
    lines = []
    lines.append("## Driver invocation overhead (fake tools, per-TU invocation)")
    lines.append("")
    lines.append("| Scenario | Routes | wall mean (s) | rec.total mean (s) | child mean (s) | startup/teardown (s) | compile overhead (s) |")
    lines.append("|---|---|---:|---:|---:|---:|---:|")
    for name, sc in results.get("scenarios", {}).items():
        wall = (sc.get("wall_s") or {}).get("mean", 0.0)
        total = (sc.get("record_total_s") or {}).get("mean", 0.0)
        child = (sc.get("child_s") or {}).get("mean", 0.0)
        startup = (sc.get("startup_teardown_s") or {}).get("mean", 0.0)
        orch = (sc.get("compile_overhead_s") or {}).get("mean", 0.0)
        lines.append("| %s | %s | %.4f | %.4f | %.4f | %.4f | %.4f |" % (
            name, ",".join(sc.get("routes") or []), wall, total, child, startup, orch))
    lines.append("")
    micro = results.get("micro", {})
    lines.append("## Microbenchmarks")
    lines.append("")
    for key in ("python_c_pass_s", "python_driver_help_s", "native_driver_help_s",
                "child_spawn_python_s"):
        if key in micro:
            m = micro[key]
            lines.append("- `%s`: median %.4fs mean %.4fs (n=%s)" % (
                key, m.get("median", 0.0), m.get("mean", 0.0), m.get("n")))
    if "sha256_file_s" in micro:
        for size, m in micro["sha256_file_s"].items():
            lines.append("- sha256 %s bytes: median %.6fs" % (size, m.get("median", 0.0)))
    if "copy_replace_s" in micro:
        for size, m in micro["copy_replace_s"].items():
            lines.append("- copy+replace %s bytes: median %.6fs" % (size, m.get("median", 0.0)))
    if "append_record_s" in micro:
        lines.append("- append_record: %.6fs/call" % micro["append_record_s"].get("per_call", 0.0))
    if "load_records_200_s" in micro:
        lines.append("- load_records(200): %.6fs/call" % micro["load_records_200_s"].get("per_call", 0.0))
    if micro.get("import_top_cumulative_us"):
        lines.append("")
        lines.append("Top imports (cumulative us): "
                     + ", ".join("%s=%d" % (i["module"], i["cumulative_us"])
                                 for i in micro["import_top_cumulative_us"][:10]))
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--python-driver", default=str(ROOT / "scripts" / "compiler_driver.py"))
    parser.add_argument("--native-driver", default=str(ROOT / "build" / "gpu2exe_driver.exe"))
    parser.add_argument("--trials", type=int, default=15)
    parser.add_argument("--work-dir", default=None)
    parser.add_argument("--out", default=None)
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--json", action="store_true", help="print JSON to stdout")
    parser.add_argument("--real", action="store_true",
                        help="measure real-tool single-TU cold/warm (requires vcvars env)")
    parser.add_argument("--real-build-dir", default=str(ROOT / "build"))
    parser.add_argument("--real-cl", default="")
    parser.add_argument("--real-trials", type=int, default=5)
    parser.add_argument("--real-tus", type=int, default=4)
    args = parser.parse_args()
    args.python_driver = pathlib.Path(args.python_driver).resolve()
    args.native_driver = pathlib.Path(args.native_driver)

    created = False
    if args.work_dir:
        base = pathlib.Path(args.work_dir).resolve()
        base.mkdir(parents=True, exist_ok=True)
    else:
        base = pathlib.Path(tempfile.mkdtemp(prefix="gpu2exe_driver_overhead_"))
        created = True
    try:
        bench = Bench(base, args)
        results = bench.run()
        text = print_markdown(results)
        if args.json:
            print(json.dumps(results, indent=2, sort_keys=True))
        else:
            print(text)
        if args.out:
            out_path = pathlib.Path(args.out)
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_text(json.dumps(results, indent=2, sort_keys=True), encoding="utf-8")
    finally:
        if created and not args.keep:
            shutil.rmtree(base, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
