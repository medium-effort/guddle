"""Parity and fake-tool tests for the native compiler driver scaffold.

Compares gpu2exe_driver.exe / gpu2exe_driver_selftest.exe against the Python
scripts/compiler_driver.py reference using fake gpu2exe/front/cl tools. No GPU,
nvcc or Visual Studio is required (fake tools are Python scripts run with
GPU2EXE_PYTHON=sys.executable).

Build first (host-only cl, seconds):
    driver\\build.ps1

Run:
    python tests\\win64\\test_native_driver.py
"""
import contextlib
import ctypes
import hashlib
import json
import os
import pathlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
PY = sys.executable
PY_DRIVER = ROOT / "scripts" / "compiler_driver.py"

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from test_hybrid_driver import FAKE_TOOL  # noqa: E402

# The shared fake tool logs concurrent tool calls through a lock-file helper with
# an unlocked fallback. Replace its append_log with a non-blocking retry lock and
# a single O_APPEND write so parallel parity runs cannot lose or tear log lines.
_APPEND_START = FAKE_TOOL.index("def append_log(")
_MAIN_START = FAKE_TOOL.index("def main():")
_ROBUST_APPEND_LOG = r'''def append_log(log_path, record):
    import msvcrt
    import time
    line = (json.dumps(record) + "\n").encode("utf-8")
    lock_path = log_path + ".lock"
    deadline = time.time() + 30.0
    lock_handle = open(lock_path, "a+b")
    try:
        lock_handle.seek(0, os.SEEK_END)
        if lock_handle.tell() == 0:
            lock_handle.write(b"\0")
            lock_handle.flush()
        while True:
            lock_handle.seek(0)
            try:
                msvcrt.locking(lock_handle.fileno(), msvcrt.LK_NBLCK, 1)
                break
            except OSError:
                if time.time() >= deadline:
                    raise
                time.sleep(0.005)
        try:
            fd = os.open(log_path, os.O_APPEND | os.O_CREAT | os.O_WRONLY, 0o666)
            try:
                os.write(fd, line)
            finally:
                os.close(fd)
        finally:
            lock_handle.seek(0)
            msvcrt.locking(lock_handle.fileno(), msvcrt.LK_UNLCK, 1)
    finally:
        lock_handle.close()


'''
FAKE_TOOL = FAKE_TOOL[:_APPEND_START] + _ROBUST_APPEND_LOG + FAKE_TOOL[_MAIN_START:]

sys.path.insert(0, str(ROOT / "scripts"))
import compiler_driver as cd  # noqa: E402
import tool_env  # noqa: E402
import toolchain_paths  # noqa: E402

_LAYOUT = toolchain_paths.layout_from_manifest(ROOT / "build" / "build-manifest.json")
DRIVER = ROOT / "build" / _LAYOUT["driver"]
SELFTEST = ROOT / "build" / _LAYOUT["driver_selftest"]


def fake_pch_bytes():
    payload = b"x"
    head = bytearray()
    head += b"GXPCH001"
    head += struct.pack("<II", 1, 0x01020304)
    head += struct.pack("<9I", 0, 0, 0, 0, 0, 0, 0, 0, 0)
    head += struct.pack("<QQQ", len(payload), 0, 0)
    head += struct.pack("<5I", 1, 1, 1, 1, 0)
    head += struct.pack("<10I", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    head += struct.pack("<4I", 0, 0, 0, 0)
    head += bytes([0, 0, 0, 0])
    head += struct.pack("<Q", 0)
    head += struct.pack("<I", 0)
    return bytes(head) + payload


@contextlib.contextmanager
def chdir(path):
    old = os.getcwd()
    os.chdir(str(path))
    try:
        yield
    finally:
        os.chdir(old)


def run_selftest(args, cwd, env=None):
    proc = subprocess.run([str(SELFTEST)] + args, cwd=str(cwd), env=env, capture_output=True,
                          text=True, errors="replace", timeout=60)
    return proc


def selftest_json(args, cwd, env=None):
    proc = run_selftest(args, cwd, env)
    if proc.returncode != 0:
        raise RuntimeError("selftest failed rc=%s args=%s stderr=%s stdout=%s" % (
            proc.returncode, args, proc.stderr, proc.stdout))
    return json.loads(proc.stdout)


def clean_env(extra=None):
    env = dict(os.environ)
    for key in tool_env.tool_env_names():
        env.pop(key, None)
    if extra:
        env.update(extra)
    return env


def _current_user_sid_text():
    """Return the current process token user SID string (mirrors daemon.cpp)."""
    from ctypes import wintypes
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    adv = ctypes.WinDLL("advapi32", use_last_error=True)
    k32.GetCurrentProcess.restype = wintypes.HANDLE
    k32.CloseHandle.argtypes = [wintypes.HANDLE]
    k32.LocalFree.argtypes = [ctypes.c_void_p]
    adv.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    adv.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p,
                                        wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
    adv.ConvertSidToStringSidW.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.LPWSTR)]

    class TokenUser(ctypes.Structure):
        class User(ctypes.Structure):
            _fields_ = [("Sid", ctypes.c_void_p)]
        _fields_ = [("User", User)]

    token = wintypes.HANDLE()
    if not adv.OpenProcessToken(k32.GetCurrentProcess(), 0x0008, ctypes.byref(token)):
        raise ctypes.WinError(ctypes.get_last_error())
    buf = ctypes.create_string_buffer(512)
    needed = wintypes.DWORD()
    try:
        if not adv.GetTokenInformation(token, 1, buf, len(buf), ctypes.byref(needed)):
            raise ctypes.WinError(ctypes.get_last_error())
        sid_ptr = ctypes.cast(buf, ctypes.POINTER(TokenUser)).contents.User.Sid
        sid_text = wintypes.LPWSTR()
        if not adv.ConvertSidToStringSidW(sid_ptr, ctypes.byref(sid_text)):
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            return sid_text.value
        finally:
            k32.LocalFree(ctypes.cast(sid_text, ctypes.c_void_p))
    finally:
        k32.CloseHandle(token)


def _daemon_pipe_name_for_test(driver_path):
    """Mirror driver/daemon.cpp daemon_instance_name() for the fake pipe server."""
    from ctypes import wintypes
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.GetCurrentProcess.restype = wintypes.HANDLE
    k32.GetCurrentProcessId.restype = wintypes.DWORD
    k32.ProcessIdToSessionId.argtypes = [wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
    k32.GetFileAttributesExW.argtypes = [wintypes.LPCWSTR, ctypes.c_int, ctypes.c_void_p]
    sid = _current_user_sid_text()

    session = wintypes.DWORD()
    if not k32.ProcessIdToSessionId(k32.GetCurrentProcessId(), ctypes.byref(session)):
        raise ctypes.WinError(ctypes.get_last_error())

    class FileTime(ctypes.Structure):
        _fields_ = [("dwLowDateTime", wintypes.DWORD), ("dwHighDateTime", wintypes.DWORD)]

    class FileAttr(ctypes.Structure):
        _fields_ = [("dwFileAttributes", wintypes.DWORD), ("ftCreationTime", FileTime),
                    ("ftLastAccessTime", FileTime), ("ftLastWriteTime", FileTime),
                    ("nFileSizeHigh", wintypes.DWORD), ("nFileSizeLow", wintypes.DWORD)]

    exe = os.path.abspath(str(driver_path))
    attr = FileAttr()
    if not k32.GetFileAttributesExW(exe, 0, ctypes.byref(attr)):
        raise ctypes.WinError(ctypes.get_last_error())
    size = (int(attr.nFileSizeHigh) << 32) | int(attr.nFileSizeLow)
    stamp = (int(attr.ftLastWriteTime.dwHighDateTime) << 32) | int(attr.ftLastWriteTime.dwLowDateTime)
    exe_sha = hashlib.sha256(pathlib.Path(exe).read_bytes()).hexdigest()
    tool = ""
    if (ROOT / "scripts" / "tool_env.py").is_file():
        try:
            scripts = str(ROOT / "scripts")
            if scripts not in sys.path:
                sys.path.insert(0, scripts)
            import tool_env
            tool = tool_env.tool_name({})
        except Exception:
            tool = ""
    parts = [sid, str(session.value)]
    if tool:
        parts.append(tool)
    parts.extend([exe, str(size), str(stamp), exe_sha, "1"])
    h = 14695981039346656037
    for byte in "|".join(parts).encode("utf-8"):
        h ^= byte
        h = (h * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return "\\\\.\\pipe\\driver-warm-%016x" % h


def _fake_daemon_once(pipe_name, state_file, got_request, result):
    """Accept one request, simulate a commit, then close without replying."""
    from ctypes import wintypes
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    adv = ctypes.WinDLL("advapi32", use_last_error=True)
    k32.CreateNamedPipeW.restype = wintypes.HANDLE
    k32.CreateNamedPipeW.argtypes = [
        wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, wintypes.DWORD,
        wintypes.DWORD, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p]
    k32.ConnectNamedPipe.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
    k32.ReadFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
                             ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
    k32.DisconnectNamedPipe.argtypes = [wintypes.HANDLE]
    k32.CloseHandle.argtypes = [wintypes.HANDLE]
    k32.LocalFree.argtypes = [ctypes.c_void_p]
    adv.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [
        wintypes.LPCWSTR, wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(wintypes.DWORD)]
    adv.ConvertStringSecurityDescriptorToSecurityDescriptorW.restype = wintypes.BOOL

    class SecurityAttributes(ctypes.Structure):
        _fields_ = [("nLength", wintypes.DWORD),
                    ("lpSecurityDescriptor", ctypes.c_void_p),
                    ("bInheritHandle", wintypes.BOOL)]

    # Mirror daemon.cpp OwnerOnly(): explicit owner and DACL for the current
    # user. The default pipe owner is the token default owner, which is
    # BUILTIN\Administrators for an elevated CI runner and would be rejected
    # by the driver's owned_by_us() check.
    sid = _current_user_sid_text()
    sddl = "O:" + sid + "D:P(A;;GA;;;" + sid + ")"
    sd = ctypes.c_void_p()
    if not adv.ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl, 1, ctypes.byref(sd), None):
        result["error"] = ctypes.get_last_error()
        return
    sa = SecurityAttributes()
    sa.nLength = ctypes.sizeof(sa)
    sa.lpSecurityDescriptor = sd
    sa.bInheritHandle = False
    invalid = ctypes.c_void_p(-1).value
    h = k32.CreateNamedPipeW(
        pipe_name,
        0x00000003 | 0x00080000,  # PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE
        0x00000000 | 0x00000000 | 0x00000008,  # byte pipe, wait, reject remote
        1, 1 << 16, 1 << 16, 0, ctypes.cast(ctypes.byref(sa), ctypes.c_void_p))
    k32.LocalFree(sd)
    if h == invalid:
        result["error"] = ctypes.get_last_error()
        return
    result["handle"] = h
    result["created"] = True
    if not k32.ConnectNamedPipe(h, None):
        err = ctypes.get_last_error()
        if err != 535:  # ERROR_PIPE_CONNECTED
            result["error"] = err
            result["handle"] = None
            k32.CloseHandle(h)
            return
    result["connected"] = True

    def read_exact(n):
        out = bytearray()
        while len(out) < n:
            chunk_len = min(65536, n - len(out))
            buf = ctypes.create_string_buffer(chunk_len)
            got = wintypes.DWORD()
            if not k32.ReadFile(h, buf, chunk_len, ctypes.byref(got), None) or got.value == 0:
                return None
            out.extend(buf.raw[:got.value])
        return bytes(out)

    try:
        header = read_exact(4)
        if header is None:
            return
        size = struct.unpack("<I", header)[0]
        if size > (16 << 20):
            return
        payload = read_exact(size)
        if payload is None:
            return
        result["requests"] = result.get("requests", 0) + 1
        result["payload_len"] = size
        state_file.write_text(json.dumps({"fake_commit": True}) + "\n", encoding="utf-8")
        result["committed"] = True
        got_request.set()
    finally:
        current = result.get("handle")
        if current:
            k32.DisconnectNamedPipe(current)
            k32.CloseHandle(current)
            result["handle"] = None


class Harness:
    def __init__(self, base):
        self.base = base
        self.tools = base / "tools"
        self.tools.mkdir()
        for name in ("gpu2exe", "front", "front_gpu", "cl"):
            (self.tools / (name + ".py")).write_text(FAKE_TOOL, encoding="utf-8")
        self.log = base / "fake_log.jsonl"
        self.config = base / "fake_config.json"
        self.tmp = base / "tmp"
        self.tmp.mkdir()

    def clear(self):
        for p in (self.log, pathlib.Path(str(self.log) + ".lock")):
            try:
                p.unlink()
            except OSError:
                pass

    def read_log(self):
        if not self.log.is_file():
            return []
        return [json.loads(ln) for ln in self.log.read_text(encoding="utf-8").splitlines()
                if ln.strip()]

    def write_config(self, config):
        self.config.write_text(json.dumps(config), encoding="utf-8")

    def env(self, extra=None):
        env = clean_env(extra)
        env.setdefault(tool_env.env_name("DRIVER_DAEMON"), "0")
        env["TEMP"] = str(self.tmp)
        env["TMP"] = str(self.tmp)
        env["FAKE_TOOL_LOG"] = str(self.log)
        env["FAKE_TOOL_CONFIG"] = str(self.config)
        env["PYTHONIOENCODING"] = "utf-8"
        env[tool_env.env_name("PYTHON")] = PY
        return env

    def compile(self, driver, cwd, state, args, config=None, driver_opts=None,
                work_dir=None, use_cache=False, env_extra=None):
        self.clear()
        self.write_config(config if config is not None else {})
        if driver == "python":
            cmd = [PY, str(PY_DRIVER)]
        else:
            cmd = [str(DRIVER)]
        cmd += [
            "--gpu2exe", str(self.tools / "gpu2exe.py"),
            "--front", str(self.tools / "front.py"),
            "--front-gpu", str(self.tools / "front_gpu.py"),
            "--cl", str(self.tools / "cl.py"),
            "--state-file", str(state),
            "--no-guard",
        ]
        if not use_cache:
            cmd.append("--no-obj-cache")
        if work_dir is not None:
            cmd += ["--work-dir", str(work_dir)]
        if driver_opts:
            cmd += list(driver_opts)
        cmd += list(args)
        call_env = dict(env_extra or {})
        if driver == "python":
            call_env.setdefault(tool_env.env_name("DRIVER"), "python")
        proc = subprocess.run(cmd, cwd=str(cwd), env=self.env(call_env), capture_output=True,
                              text=True, errors="replace", timeout=60)
        calls = self.read_log()
        records = []
        if state.is_file():
            records = [json.loads(ln) for ln in state.read_text(encoding="utf-8").splitlines()
                       if ln.strip()]
        return proc, calls, records


TMP_RE = re.compile(r"[^\s\"']*?gpu2exe_driver_[^\\/\s\"']+")
PCH_RE = re.compile(r"[^\s\"']*?gpu2exe_pch_[^\\/\s\"']+")
TMPPID_RE = re.compile(r"\.tmp\.\d+")


def normalize_paths_token(value):
    value = TMP_RE.sub("gpu2exe_driver_X", value)
    value = PCH_RE.sub("gpu2exe_pch_X", value)
    value = TMPPID_RE.sub(".tmp.PID", value)
    value = re.sub(r"(gpu2exe_driver_X[\\/])b\d{4}", r"\1bXXXX", value)
    value = re.sub(r"(gpu2exe_driver_X[\\/])ir\d{4}", r"\1irXXXX", value)
    value = re.sub(r"pch_[^\\/\s\"']+(?=[\\/])", "pch_X", value)
    return value


def normalize_calls(calls):
    out = []
    for rec in calls:
        if rec.get("tool") == "emit_trace":
            out.append({
                "tool": "emit_trace",
                "event": rec.get("event"),
                "name": rec.get("name"),
                "input": normalize_paths_token(str(rec.get("input", ""))),
                "output": normalize_paths_token(str(rec.get("output", ""))),
            })
            continue
        argv = [normalize_paths_token(a) for a in rec.get("argv", [])]
        out.append({"tool": rec.get("tool"), "argv": argv})
    return out


def canonicalize_parallel_calls(calls):
    """Canonicalize scheduling-dependent parallel gpu2exe batch grouping.

    Non-direct gpu2exe C/C++ batches are formed from whichever CPU-front items
    happen to be queued when the GPU worker wakes, so identical runs can emit
    one multi-input batch or several single-input batches with completion-order
    inputs. Expand each batch into one strict logical invocation per input,
    preserving the exact flags and outdir token, so every required tool call
    and argument is still verified without depending on thread timing.
    """
    out = []
    for rec in calls:
        argv = rec.get("argv")
        if (rec.get("tool") == "gpu2exe" and isinstance(argv, list)
                and len(argv) >= 4 and argv[0] == "-c" and argv[1] == "--outdir"
                and not any(str(a).startswith("--from-ir") for a in argv[2:])):
            prefix = argv[:3]
            rest = argv[3:]
            trailing = []
            for idx, arg in enumerate(rest):
                if str(arg).startswith("-"):
                    trailing = rest[idx:]
                    inputs = rest[:idx]
                    break
            else:
                inputs = rest
            if not inputs:
                out.append(rec)
                continue
            for inp in inputs:
                out.append({"tool": "gpu2exe", "argv": prefix + [inp] + trailing})
        else:
            out.append(rec)
    return out


def normalize_record(rec):
    out = {}
    for key, value in rec.items():
        if key in ("ts", "seconds"):
            continue
        if key == "gpu_fail_log" and isinstance(value, str):
            value = normalize_paths_token(value)
        out[key] = value
    out["seconds_keys"] = sorted((rec.get("seconds") or {}).keys())
    return out


def normalize_text(text):
    text = normalize_paths_token(text)
    lines = [ln for ln in text.splitlines() if not ln.startswith("gpu2exe-driver: kept temp dir")]
    return "\n".join(lines)


def sorted_lines(text):
    return sorted(normalize_text(text).splitlines())


def main():
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok), detail))

    if not DRIVER.is_file() or not SELFTEST.is_file():
        print("SKIP: build driver first with driver\\build.ps1 (%s missing)" % DRIVER)
        return 0

    with tempfile.TemporaryDirectory(prefix="g2e_native_driver_") as temp:
        base = pathlib.Path(temp)
        h = Harness(base)

        # --- 1. Argument / TU-list parity through the selftest exe. ---
        work = base / "args_work"
        (work / "src").mkdir(parents=True)
        (work / "include").mkdir()
        (work / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        (work / "src" / "bar.c").write_text("int bar(void) { return 2; }\n", encoding="utf-8")
        (work / "src" / "bler_conditioner.cpp").write_text("int b() { return 3; }\n", encoding="utf-8")
        (work / "names.txt").write_text("# comment\nfoo.cpp\nbler_conditioner.cpp\n", encoding="utf-8")
        (work / "flags.rsp").write_text('"/std:c++20" /EHsc "/DNAME=hello world"\n', encoding="utf-8")

        arg_cases = [
            ["--direct-ir", "/nologo", "/c", "/Fofoo.obj", "/std:c++20", "/EHsc", "/MT",
             "/D_ITERATOR_DEBUG_LEVEL=2", "src/foo.cpp"],
            ["/c", "/Fo:outdir\\", "/Iinclude", "/Iattached", "/D", "X=1", "/DY=2", "/FI",
             "pre.hpp", "/FIattached.hpp", "/std:c17", "/std:clatest", "/TC", "/TP", "/MP",
             "/showIncludes", "src/bar.c", "src/foo.cpp"],
            ["/c", "/FoC:\\ignored.obj", "/Fe:ignored.exe", "/Fdignored.pdb", "/E", "/EP", "/P",
             "src/foo.cpp"],
            ["--no-default-cpu-o2", "--cpu-o2-list", "bler_conditioner.cpp,src/bar.c;foo.cpp",
             "/c", "src/bler_conditioner.cpp", "src/foo.cpp"],
            ["--cpu-o2-list", "@names.txt", "/c", "src/bler_conditioner.cpp"],
            ["--timeout", "5", "--front-timeout", "2", "/c", "src/foo.cpp"],
            ["--no-obj-cache", "--obj-cache-limit-mb", "128", "--obj-cache-limit-bytes", "1024",
             "--obj-cache-dir", "cache_custom", "/c", "src/foo.cpp"],
            ["--no-abi-normalize", "--jobs", "3", "--gpu-batch-size", "5",
             "--max-gpu-c-bytes", "123", "--max-gpu-preprocessed-bytes", "456",
             "--steal-min-bytes", "7", "--work-steal", "/c", "src/foo.cpp"],
            ["--from-ir-batch-max", "4", "--from-ir-batch-wait-ms", "25",
             "/c", "src/foo.cpp"],
            ["--", "--weird-flag", "src/foo.cpp"],
            ["@flags.rsp", "/c", "src/foo.cpp"],
            ["/c", "/Fooutdir\\", "src/foo.cpp", "src/bar.c"],
        ]
        for idx, case in enumerate(arg_cases):
            with chdir(work):
                py_opts, py_cl = cd.parse_driver_args(list(case))
                py_info = cd.parse_cl_args(py_cl)
                py_norm = cd.normalize_cl_flags(py_info["flags"], py_opts["normalize_abi"])
                py_force = cd.force_o2(py_norm)
                py_gpu = cd.translate_gpu_c_flags(py_info["flags"])
                py_items = []
                for src in py_info["sources"]:
                    py_items.append({
                        "source": src,
                        "kind": cd.source_kind(src, py_info),
                        "obj": cd.output_path_for(src, py_info["out_spec"], len(py_info["sources"])),
                        "display": cd.display_tu(src),
                        "cpu_o2": cd.is_cpu_o2(src, py_opts["cpu_o2"]),
                    })
            proc = run_selftest(["args"] + list(case), work, env=clean_env())
            native = json.loads(proc.stdout) if proc.stdout.strip() else {}
            py_json = json.loads(json.dumps({
                "opts": py_opts,
                "cl_info": {k: py_info[k] for k in (
                    "sources", "flags", "out_spec", "show_includes", "is_compile",
                    "force_cpp", "force_c")},
                "normalized_flags": py_norm,
                "force_o2_flags": py_force,
                "gpu_c_flags": py_gpu,
                "items": py_items,
            }, sort_keys=True))
            check("args case %d rc 0" % idx, proc.returncode == 0, proc.stderr)
            for key in ("opts", "cl_info", "normalized_flags", "force_o2_flags", "gpu_c_flags",
                        "items"):
                check("args case %d %s parity" % (idx, key),
                      native.get(key) == py_json.get(key),
                      "python=%r native=%r" % (py_json.get(key), native.get(key)))

        # CPU_O2_TUS env parity.
        with chdir(work):
            old = os.environ.get("CPU_O2_TUS")
            os.environ["CPU_O2_TUS"] = "env_one.cpp;env_two.c"
            try:
                py_opts, _ = cd.parse_driver_args(["/c", "src/foo.cpp"])
            finally:
                if old is None:
                    os.environ.pop("CPU_O2_TUS", None)
                else:
                    os.environ["CPU_O2_TUS"] = old
        native = selftest_json(["args", "/c", "src/foo.cpp"], work,
                               env=clean_env({"CPU_O2_TUS": "env_one.cpp;env_two.c"}))
        check("CPU_O2_TUS env parity", native.get("opts", {}).get("cpu_o2") == py_opts["cpu_o2"],
              (native.get("opts", {}).get("cpu_o2"), py_opts["cpu_o2"]))

        # Error message parity.
        error_cases = [["--bogus"], ["--jobs"], ["--jobs", "x"], ["--timeout", "abc"],
                       ["--from-ir-batch-max", "x"], ["--from-ir-batch-wait-ms", "x"]]
        for idx, case in enumerate(error_cases):
            py_error = ""
            try:
                with chdir(work):
                    cd.parse_driver_args(list(case))
            except cd.DriverError as exc:
                py_error = str(exc)
            proc = run_selftest(["args"] + case, work, env=clean_env())
            native_error = ""
            try:
                native_error = json.loads(proc.stdout).get("error", "")
            except ValueError:
                pass
            check("error case %d parity" % idx,
                  proc.returncode == 2 and native_error == py_error,
                  "python=%r native=%r rc=%s" % (py_error, native_error, proc.returncode))

        # Windows CRT command-line quoting and forbidden control characters.
        quote_cases = [
            ("empty", "", '""'),
            ("plain", "plain", "plain"),
            ("trailing backslash unquoted", "C:\\path\\plain\\", "C:\\path\\plain\\"),
            ("space", "a b", '"a b"'),
            ("tab", "a\tb", '"a\tb"'),
            ("path with space", "C:\\dir with space\\file.cpp",
             '"C:\\dir with space\\file.cpp"'),
            ("trailing backslash quoted", "C:\\dir with space\\",
             r'"C:\dir with space\\"'),
            ("two trailing backslashes quoted", "a b\\\\", r'"a b\\\\"'),
            ("embedded quotes", '-DFOO="bar"', r'"-DFOO=\"bar\""'),
            ("quote without space", 'a"b', r'"a\"b"'),
            ("backslash before quote", r'a\"b', r'"a\\\"b"'),
            ("single quote char", '"', r'"\""'),
        ]
        for name, raw, expected in quote_cases:
            native = selftest_json(["quote-arg-hex", raw.encode("utf-8").hex()],
                                   base, env=clean_env())
            check("quote-arg-windows %s" % name,
                  native.get("accepted") is True and native.get("quoted") == expected,
                  (raw, expected, native))
        for name, raw in (("nul", "a\x00b"), ("cr", "a\rb"),
                          ("lf", "a\nb"), ("vt", "a\vb")):
            native = selftest_json(["quote-arg-hex", raw.encode("utf-8").hex()],
                                   base, env=clean_env())
            check("quote-arg-windows rejects %s" % name,
                  native.get("accepted") is False and native.get("quoted") is None,
                  (raw, native))

        # GPU failure classifier parity (incl. limit, VRAM budget, OOM).
        classify_messages = [
            ("gpu2exe: error: D:/work/tu.c: in function 'f92': the code is nested too deeply",
             "gpu2exe_limit"),
            ("gpu2exe: error: tu.c: in function 'f1': too many variables, typedefs, or "
             "`case`, `break` or `continue` statements", "gpu2exe_limit"),
            ("gpu2exe: error: too many declarations in one batch; compile fewer files at once",
             "gpu2exe_limit"),
            ("gpu2exe: error: tu.c: too many symbols in one source file", "gpu2exe_limit"),
            ("gpu2exe: error: tu.c: in function 'f1': function too large", "gpu2exe_limit"),
            ("gpu2exe: error: tu.c: in function 'f1': out of memory for generated code; "
             "compile fewer files at once", "gpu2exe_limit"),
            ("gpu2exe: error: not enough room for the intermediate code; "
             "compile fewer files at once", "gpu2exe_limit"),
            ("gpu2exe: error: not enough room for the machine code; "
             "compile fewer files at once", "gpu2exe_limit"),
            ("gpu2exe: error: GPU VRAM budget exceeded while growing Preprocessed source "
             "(need 1.0 MiB, tracked 1.0 MiB, budget 1 MiB); compile fewer files per wave "
             "(lower --batch-size)", "gpu2exe_vram_budget"),
            ("gpu2exe: error: ir-bundle: out of memory", "gpu2exe_oom"),
            ("error: does not support SSE/AVX intrinsics", "gpu2exe_unsupported_simd"),
            ("gpu2exe: error: internal gpu2exe failure", "gpu2exe_failed"),
        ]
        for idx, (message, expected_reason) in enumerate(classify_messages):
            py_reason, py_log = cd.classify_gpu_failure(
                {"timed_out": False, "rc": 1, "log": message}, "")
            native = selftest_json(["classify-gpu", "1", message], base, env=clean_env())
            check("classify-gpu parity %d (%s)" % (idx, expected_reason),
                  py_reason == expected_reason and native.get("reason") == py_reason
                  and native.get("log") == py_log, (message, py_reason, native))
        native = selftest_json(["classify-gpu", "1", "", "timeout"], base, env=clean_env())
        py_reason, _ = cd.classify_gpu_failure(
            {"timed_out": True, "rc": 1, "log": ""}, "")
        check("classify-gpu timeout parity",
              native.get("reason") == py_reason == "gpu2exe_timeout",
              (py_reason, native))

        # --- 2. PCH helper parity. ---
        pch_dir = base / "pch"
        pch_dir.mkdir()
        valid_pch = pch_dir / "valid.pch"
        valid_pch.write_bytes(fake_pch_bytes())
        corrupt_variants = {}
        blob = fake_pch_bytes()
        for name, data in (
            ("truncated.pch", blob[:100]),
            ("bad_magic.pch", b"GXPCH999" + blob[8:]),
            ("bad_version.pch", blob[:8] + struct.pack("<I", 2) + blob[12:]),
            ("bad_endian.pch", blob[:12] + struct.pack("<I", 0x04030201) + blob[16:]),
            ("bad_payload.pch", blob[:-1] + bytes([blob[-1] ^ 0xFF])),
            ("bad_nseg.pch", blob[:164] + struct.pack("<I", 2) + blob[168:]),
        ):
            p = pch_dir / name
            p.write_bytes(data)
            corrupt_variants[name] = p
        for path in [valid_pch] + list(corrupt_variants.values()):
            native = selftest_json(["pch-validate", str(path)], base)
            expected = bool(cd.pch_cache_file_valid(str(path)))
            check("pch validate %s" % path.name, native.get("valid") == expected,
                  (native, expected))

        front_file = pch_dir / "front.bin"
        front_file.write_bytes(b"MZ" + bytes(range(256)) * 8)
        native = selftest_json(["pch-front-fp", str(front_file)], base)
        check("pch front fingerprint parity",
              native.get("sha256") == cd.pch_front_fingerprint(str(front_file)),
              native)

        # Preprocessed cluster files.
        shared_a = ('#line 1 "shared.hpp"\n'
                    "struct SharedA { int x; int y; };\n"
                    "int shared_a_value = 1;\n"
                    "float shared_a_helper(float v);\n" * 4)
        shared_b = ('#line 1 "shared_b.hpp"\n'
                    "struct SharedB { double d; };\n"
                    "int shared_b_value = 2;\n"
                    "long shared_b_helper(long v);\n" * 3)
        f1 = pch_dir / "tu1.i"
        f2 = pch_dir / "tu2.i"
        f3 = pch_dir / "tu3.i"
        f4 = pch_dir / "tu4.i"
        f5 = pch_dir / "tu5.i"
        f1.write_text("// prelude one\n" + shared_a + "int only_one;\n", encoding="utf-8")
        f2.write_text("// prelude two\n" + shared_a + "int only_two;\n", encoding="utf-8")
        f3.write_text("// prelude three\n" + shared_b + "int only_three;\n", encoding="utf-8")
        f4.write_text("// prelude four\n" + shared_b + "int only_four;\n", encoding="utf-8")
        f5.write_text("int no_markers_here;\n", encoding="utf-8")
        cluster_files = [f1, f2, f3, f4, f5]

        marker_lists = [cd.pch_marker_offsets(str(p)) for p in cluster_files]
        for path in cluster_files:
            native = selftest_json(["pch-markers", str(path)], base)
            expected = [[off, p] for off, p in cd.pch_marker_offsets(str(path))]
            check("pch markers %s parity" % path.name,
                  native.get("markers") == expected, (native, expected))

        for combo in ([f1, f2], [f3, f4], [f1, f2, f3], [f1, f2, f3, f4], [f1, f5]):
            native = selftest_json(["pch-common-anchor"] + [str(p) for p in combo], base)
            anchor, offsets = cd.pch_common_anchor([str(p) for p in combo])
            check("pch common anchor %s parity" % [p.name for p in combo],
                  native.get("anchor") == anchor and native.get("offsets") == list(offsets),
                  (native, anchor, offsets))

        # Prefix reason / meaningful.
        prefix_samples = {
            "meaningful.i": b"int a;\nint b;\n",
            "comment_only.i": b"// comment\n/* block */\n#foo\n",
            "short.i": b"int a;\n",
            "no_newline.i": b"int declaration_without_newline",
            "ws_only.i": b"   \n\t\n",
            "almost.i": b"#include <x>\nstruct S { int x; };\n",
        }
        for name, data in prefix_samples.items():
            path = pch_dir / name
            path.write_bytes(data)
            native = selftest_json(["pch-prefix-info", str(path)], base)
            reason = cd.pch_prefix_skip_reason(data)
            check("pch prefix info %s parity" % name,
                  native.get("reason") == reason
                  and native.get("meaningful") == (reason == ""),
                  (native, reason))

        inert_samples = {
            "inert_comments.i": (b"  // hi\n/* block */\n#line 1 \"x\"\n#pragma once\n"
                                 b"#pragma region foo\n"),
            "inert_pack.i": b"#pragma pack(push, 1)\n",
            "inert_packword.i": b"#pragma pack_ok\n",
            "not_inert_code.i": b"int x;\n",
            "not_inert_unclosed.i": b"/* never closed\n",
        }
        for name, data in inert_samples.items():
            path = pch_dir / name
            path.write_bytes(data)
            for limit in (0, len(data), max(1, len(data) // 2)):
                native = selftest_json(["pch-leading-inert", str(path), str(limit)], base)
                expected = bool(cd.pch_prelude_is_inert(str(path), limit))
                check("pch inert %s limit %d" % (name, limit),
                      native.get("inert") == expected, (native, expected))

        native = selftest_json(["pch-plan"] + [str(p) for p in cluster_files], base)
        py_plans = cd.pch_plan_groups([str(p) for p in cluster_files])
        expected_plans = []
        for anchor, idxs, offsets, prefix, common in py_plans:
            expected_plans.append({
                "anchor": anchor,
                "idxs": list(idxs),
                "offsets": list(offsets),
                "prefix_len": len(prefix),
                "prefix_sha256": hashlib.sha256(prefix).hexdigest(),
                "common": common,
            })
        check("pch plan groups parity", native.get("plans") == expected_plans,
              (native.get("plans"), expected_plans))

        prefix_file = pch_dir / "prefix_bytes.i"
        prefix_file.write_bytes(b"int shared;\nstruct S { int v; };\n")
        native = selftest_json(["pch-cache-digest", str(prefix_file), str(front_file)], base)
        fp = cd.pch_front_fingerprint(str(front_file))
        key = hashlib.sha256()
        key.update(cd.PCH_MAGIC)
        key.update(hashlib.sha256(prefix_file.read_bytes()).digest())
        key.update(fp.encode("ascii"))
        expected_digest = key.hexdigest()
        check("pch cache digest parity",
              native.get("digest") == expected_digest
              and native.get("front_fingerprint") == fp,
              (native, expected_digest, fp))

        # --- 3. Fake-tool end-to-end single-TU parity. ---
        def parity_case(name, args, config=None, driver_opts=None, source="foo.cpp",
                        source_text="int foo() { return 1; }\n", expect_rc=0):
            case_dir = base / ("case_" + name)
            (case_dir / "src").mkdir(parents=True)
            (case_dir / "src" / source).write_text(source_text, encoding="utf-8")
            (case_dir / "work").mkdir()
            state = case_dir / "state.jsonl"
            py_proc, py_calls, py_records = h.compile(
                "python", case_dir, state, list(args), config=config, driver_opts=driver_opts,
                work_dir=case_dir / "work")
            py_calls_norm = normalize_calls(py_calls)
            py_records_norm = [normalize_record(r) for r in py_records]
            # Run native with a clean state and log on the same work dir.
            try:
                state.unlink()
            except OSError:
                pass
            nv_proc, nv_calls, nv_records = h.compile(
                "native", case_dir, state, list(args), config=config, driver_opts=driver_opts,
                work_dir=case_dir / "work")
            nv_calls_norm = normalize_calls(nv_calls)
            nv_records_norm = [normalize_record(r) for r in nv_records]
            check("parity %s rc" % name, nv_proc.returncode == py_proc.returncode == expect_rc,
                  "py=%s nv=%s stderr=%s" % (py_proc.returncode, nv_proc.returncode,
                                             nv_proc.stderr))
            check("parity %s tool calls" % name, nv_calls_norm == py_calls_norm,
                  "python=%r native=%r" % (py_calls_norm, nv_calls_norm))
            check("parity %s records" % name, nv_records_norm == py_records_norm,
                  "python=%r native=%r" % (py_records_norm, nv_records_norm))
            check("parity %s stdout" % name,
                  normalize_text(nv_proc.stdout) == normalize_text(py_proc.stdout),
                  "python=%r native=%r" % (py_proc.stdout, nv_proc.stdout))
            check("parity %s stderr" % name,
                  normalize_text(nv_proc.stderr) == normalize_text(py_proc.stderr),
                  "python=%r native=%r" % (py_proc.stderr, nv_proc.stderr))

        parity_case("c_gpu", ["/nologo", "/c", "/Foout\\hello.obj", "/DHELLO=1", "/Iinc",
                              "/MD", "/O2", "src/hello.c"], source="hello.c",
                    source_text="int hello(void) { return 1; }\n")
        # Output dirs are created by the driver when needed.
        parity_case("c_showincludes", ["/c", "/Foout\\show.obj", "/showIncludes", "src/show.c"],
                    source="show.c", source_text="int show(void) { return 2; }\n")
        parity_case("cpp_front", ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "/EHsc",
                                  "/MT", "/D_ITERATOR_DEBUG_LEVEL=2", "/showIncludes",
                                  "src/foo.cpp"])
        parity_case("cpp_direct_ir", ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "/EHsc",
                                      "src/foo.cpp"], driver_opts=["--direct-ir"])
        parity_case("cpp_direct_ir_parse_fail", ["/nologo", "/c", "/Foout\\foo.obj",
                                                 "src/foo.cpp"],
                    config={"front": {"mode": "fail_parse"}}, driver_opts=["--direct-ir"])
        parity_case("cpp_front_fail", ["/nologo", "/c", "/Foout\\foo.obj", "src/foo.cpp"],
                    config={"front": {"mode": "fail_parse"}})
        parity_case("cpp_gpu_front_fallback", ["/nologo", "/c", "/Foout\\foo.obj",
                                               "src/foo.cpp"],
                    config={"front_gpu": {"mode": "fail_parse"}}, driver_opts=["--gpu-front"])
        parity_case("cpu_o2", ["/c", "/Foout\\bler_conditioner.obj", "/Od", "/arch:AVX2",
                               "src/bler_conditioner.cpp"],
                    source="bler_conditioner.cpp",
                    source_text="int b() { return 3; }\n")
        parity_case("strict_no_fallback", ["/c", "/Foout\\hello.obj", "src/hello.c"],
                    config={"gpu2exe": {"mode": "fail_simd"}}, driver_opts=["--strict"],
                    source="hello.c", source_text="int hello(void) { return 1; }\n", expect_rc=1)
        parity_case("msvc_fallback", ["/c", "/Foout\\hello.obj", "/showIncludes", "src/hello.c"],
                    config={"gpu2exe": {"mode": "fail_generic"}},
                    source="hello.c", source_text="int hello(void) { return 1; }\n")
        parity_case("cpp_direct_ir_front_gpu_fail_ir_gap",
                    ["/c", "/Foout\\foo.obj", "src/foo.cpp"],
                    config={"front_gpu": {"mode": "ir_gap"}}, driver_opts=["--direct-ir",
                                                                          "--gpu-front"])
        parity_case("c_gpu_timeout", ["/c", "/Foout\\hello.obj", "src/hello.c"],
                    config={"gpu2exe": {"mode": "timeout_ok"}}, driver_opts=["--timeout", "2"],
                    source="hello.c", source_text="int hello(void) { return 1; }\n")
        parity_case("c_gpu_max_c", ["/c", "/Foout\\foo.obj", "src/foo.cpp"],
                    config={"front": {"mode": "ok"}}, driver_opts=["--max-gpu-c-bytes", "1"])

        # --- 4. Object cache hook: cold store, warm restore, cross compatibility. ---
        cache_case = base / "cache_case"
        (cache_case / "src").mkdir(parents=True)
        (cache_case / "work").mkdir()
        (cache_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        dep_header = cache_case / "dep.hpp"
        dep_header.write_text("// cache dependency header\nint dep_value;\n", encoding="utf-8")
        cache_config = {
            "cl": {
                "preprocess_text": '#line 1 "%s"\n#line 1 "fake.i"\nint fake_preprocessed;\n'
                % str(dep_header)
            }
        }
        cache_args = ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp"]
        cache_opts = ["--direct-ir"]
        cache_work = cache_case / "work"
        cache_state = cache_case / "state.jsonl"
        cache_root = cache_work / "gpu2exe_obj_cache"

        py_cold_proc, py_cold_calls, py_cold_recs = h.compile(
            "python", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache python cold rc 0", py_cold_proc.returncode == 0,
              py_cold_proc.stderr)
        check("cache python cold route",
              bool(py_cold_recs) and py_cold_recs[-1].get("route") == "gpu_direct_ir"
              and py_cold_recs[-1].get("cache_hit") is False, py_cold_recs)
        py_key_dirs = [p for p in cache_root.iterdir() if p.is_dir()] if cache_root.is_dir() else []
        check("cache python cold created one entry", len(py_key_dirs) == 1,
              [p.name for p in py_key_dirs])
        py_key = py_key_dirs[0].name if py_key_dirs else ""
        py_manifest_path = py_key_dirs[0] / "manifest.json" if py_key_dirs else None
        py_manifest = json.loads(py_manifest_path.read_text(encoding="utf-8")) \
            if py_manifest_path and py_manifest_path.is_file() else {}
        py_object_bytes = (py_key_dirs[0] / "object.obj").read_bytes() if py_key_dirs else b""

        try:
            cache_state.unlink()
        except OSError:
            pass
        py_warm_proc, py_warm_calls, py_warm_recs = h.compile(
            "python", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache python warm route cached_obj",
              py_warm_proc.returncode == 0 and not py_warm_calls
              and bool(py_warm_recs) and py_warm_recs[-1].get("route") == "cached_obj"
              and py_warm_recs[-1].get("cache_hit") is True,
              (py_warm_proc.stderr, py_warm_calls, py_warm_recs))
        py_warm_rec = normalize_record(py_warm_recs[-1]) if py_warm_recs else {}

        try:
            cache_state.unlink()
        except OSError:
            pass
        nv_warm_proc, nv_warm_calls, nv_warm_recs = h.compile(
            "native", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache native reads python entry (warm hit)",
              nv_warm_proc.returncode == 0 and not nv_warm_calls
              and bool(nv_warm_recs) and nv_warm_recs[-1].get("route") == "cached_obj"
              and nv_warm_recs[-1].get("cache_hit") is True,
              (nv_warm_proc.stderr, nv_warm_calls, nv_warm_recs))
        check("cache native warm record parity",
              bool(nv_warm_recs) and normalize_record(nv_warm_recs[-1]) == py_warm_rec,
              (normalize_record(nv_warm_recs[-1]) if nv_warm_recs else None, py_warm_rec))
        check("cache native creates tool hash sidecar",
              (cache_root / ".tool_hash_cache.json").is_file(),
              list(cache_root.iterdir()) if cache_root.is_dir() else [])

        # Native cold store, then Python warm restore from the native entry.
        shutil.rmtree(cache_root, ignore_errors=True)
        try:
            cache_state.unlink()
        except OSError:
            pass
        nv_cold_proc, nv_cold_calls, nv_cold_recs = h.compile(
            "native", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache native cold rc 0",
              nv_cold_proc.returncode == 0 and bool(nv_cold_recs)
              and nv_cold_recs[-1].get("route") == "gpu_direct_ir"
              and nv_cold_recs[-1].get("cache_hit") is False,
              (nv_cold_proc.stderr, nv_cold_recs))
        nv_key_dirs = [p for p in cache_root.iterdir() if p.is_dir()] if cache_root.is_dir() else []
        check("cache native cold entry key matches python",
              len(nv_key_dirs) == 1 and nv_key_dirs[0].name == py_key,
              ([p.name for p in nv_key_dirs], py_key))
        nv_manifest = json.loads((nv_key_dirs[0] / "manifest.json").read_text(encoding="utf-8")) \
            if nv_key_dirs else {}
        py_cmp = {k: v for k, v in py_manifest.items() if k != "created_ns"}
        nv_cmp = {k: v for k, v in nv_manifest.items() if k != "created_ns"}
        check("cache native manifest matches python",
              bool(nv_cmp) and nv_cmp == py_cmp,
              "python=%r native=%r" % (py_cmp, nv_cmp))
        check("cache native object bytes match python",
              bool(nv_key_dirs) and (nv_key_dirs[0] / "object.obj").read_bytes() == py_object_bytes)
        check("cache manifest records header dep",
              isinstance(py_manifest.get("deps"), list) and len(py_manifest.get("deps")) == 1
              and py_manifest["deps"][0][0] == str(dep_header),
              py_manifest.get("deps"))

        try:
            cache_state.unlink()
        except OSError:
            pass
        py_from_native_proc, py_from_native_calls, py_from_native_recs = h.compile(
            "python", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache python reads native entry (warm hit)",
              py_from_native_proc.returncode == 0 and not py_from_native_calls
              and bool(py_from_native_recs)
              and py_from_native_recs[-1].get("route") == "cached_obj"
              and py_from_native_recs[-1].get("cache_hit") is True,
              (py_from_native_proc.stderr, py_from_native_calls, py_from_native_recs))

        # Dependency mtime change invalidates the entry.
        dep_header.write_text("// cache dependency header changed\nint dep_value;\n",
                              encoding="utf-8")
        try:
            cache_state.unlink()
        except OSError:
            pass
        nv_inv_proc, nv_inv_calls, nv_inv_recs = h.compile(
            "native", cache_case, cache_state, cache_args, config=cache_config,
            driver_opts=cache_opts, work_dir=cache_work, use_cache=True)
        check("cache native dep mtime change invalidates",
              nv_inv_proc.returncode == 0 and bool(nv_inv_recs)
              and nv_inv_recs[-1].get("route") != "cached_obj",
              (nv_inv_proc.stderr, nv_inv_recs))

        # --obj-cache-dir and GPU2EXE_OBJ_CACHE_DIR root rules (main 8d560a4).
        cd_case = base / "cache_dir_case"
        (cd_case / "src").mkdir(parents=True)
        (cd_case / "work").mkdir()
        (cd_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        cd_args = ["/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp"]
        custom_base = cd_case / "custom_cache"
        cd_state = cd_case / "state.jsonl"
        cd_opts = ["--direct-ir", "--obj-cache-dir", str(custom_base)]
        py_cd_proc, _, py_cd_recs = h.compile(
            "python", cd_case, cd_state, cd_args, driver_opts=cd_opts,
            work_dir=cd_case / "work", use_cache=True)
        py_cd_entries = [p for p in (custom_base / "gpu2exe_obj_cache").iterdir()
                         if p.is_dir()] if (custom_base / "gpu2exe_obj_cache").is_dir() else []
        check("cache dir python creates custom/gpu2exe_obj_cache entry",
              py_cd_proc.returncode == 0 and len(py_cd_entries) == 1,
              (py_cd_proc.stderr, [p.name for p in py_cd_entries]))
        try:
            cd_state.unlink()
        except OSError:
            pass
        nv_cd_proc, nv_cd_calls, nv_cd_recs = h.compile(
            "native", cd_case, cd_state, cd_args, driver_opts=cd_opts,
            work_dir=cd_case / "work", use_cache=True)
        check("cache dir native warm reads python entry in custom dir",
              nv_cd_proc.returncode == 0 and not nv_cd_calls
              and bool(nv_cd_recs) and nv_cd_recs[-1].get("route") == "cached_obj",
              (nv_cd_proc.stderr, nv_cd_calls, nv_cd_recs))

        named_base = cd_case / "gpu2exe_obj_cache_custom"
        try:
            cd_state.unlink()
        except OSError:
            pass
        nv_named_proc, _, nv_named_recs = h.compile(
            "native", cd_case, cd_state, cd_args,
            driver_opts=["--direct-ir", "--obj-cache-dir", str(named_base)],
            work_dir=cd_case / "work", use_cache=True)
        named_entries = [p for p in named_base.iterdir() if p.is_dir()] \
            if named_base.is_dir() else []
        check("cache dir basename starting gpu2exe_obj_cache is used directly",
              nv_named_proc.returncode == 0 and len(named_entries) == 1
              and not (named_base / "gpu2exe_obj_cache").exists(),
              (nv_named_proc.stderr, [p.name for p in named_entries]))
        try:
            cd_state.unlink()
        except OSError:
            pass
        py_named_proc, py_named_calls, py_named_recs = h.compile(
            "python", cd_case, cd_state, cd_args,
            driver_opts=["--direct-ir", "--obj-cache-dir", str(named_base)],
            work_dir=cd_case / "work", use_cache=True)
        check("cache dir python warm reads native entry in named dir",
              py_named_proc.returncode == 0 and not py_named_calls
              and bool(py_named_recs) and py_named_recs[-1].get("route") == "cached_obj",
              (py_named_proc.stderr, py_named_calls, py_named_recs))

        env_base = cd_case / "env_cache"
        try:
            cd_state.unlink()
        except OSError:
            pass
        nv_env_proc, _, nv_env_recs = h.compile(
            "native", cd_case, cd_state, cd_args, driver_opts=["--direct-ir"],
            work_dir=cd_case / "work", use_cache=True,
            env_extra={"GPU2EXE_OBJ_CACHE_DIR": str(env_base)})
        env_entries = [p for p in (env_base / "gpu2exe_obj_cache").iterdir()
                       if p.is_dir()] if (env_base / "gpu2exe_obj_cache").is_dir() else []
        check("cache dir env GPU2EXE_OBJ_CACHE_DIR selects root",
              nv_env_proc.returncode == 0 and len(env_entries) == 1,
              (nv_env_proc.stderr, [p.name for p in env_entries]))

        # --- 4b. Stat-keyed dependency-manifest shortcut on warm native runs. ---
        def pp_manifest_files(work_dir):
            root = work_dir / "gpu2exe_preprocess_cache"
            return sorted(root.glob("*.json")) if root.is_dir() else []

        def cl_prep_calls(calls):
            return [c for c in calls
                    if c.get("tool") == "cl" and "/P" in c.get("argv", [])]

        def cl_compile_calls(calls):
            return [c for c in calls
                    if c.get("tool") == "cl" and "/c" in c.get("argv", [])]

        def make_pp_case(name):
            case = base / ("pp_" + name)
            (case / "src").mkdir(parents=True)
            work = case / "work"
            work.mkdir()
            source = case / "src" / "warm.cpp"
            source.write_text("int pp_warm() { return 1; }\n", encoding="utf-8")
            header = case / "pp_dep.hpp"
            header.write_text("int pp_dep = 1;\n", encoding="utf-8")
            pre_text = '#line 1 "%s"\n#line 1 "%s"\nint pp_pre;\n' % (header, source)
            config = {"cl": {"preprocess_text": pre_text}}
            args = ["/nologo", "/c", "/Foout\\warm.obj", "/std:c++20", "src/warm.cpp"]
            opts = ["--direct-ir"]
            return case, work, source, header, config, args, opts

        def compile_pp(case, work, state_name, args, config, opts, env_extra=None):
            state = case / state_name
            try:
                state.unlink()
            except OSError:
                pass
            return h.compile("native", case, state, args, config=config,
                             driver_opts=opts, work_dir=work, use_cache=True,
                             env_extra=env_extra)

        # Warm hit: cold native stores the manifest, a later run restores the
        # object without cl /P even if the content-keyed manifest.json is gone.
        case_a, work_a, src_a, hdr_a, cfg_a, args_a, opts_a = make_pp_case("hit")
        src_stat_a = src_a.stat()
        hdr_stat_a = hdr_a.stat()
        cold_a = compile_pp(case_a, work_a, "cold.jsonl", args_a, cfg_a, opts_a)
        manifests_a = pp_manifest_files(work_a)
        manifest_a = {}
        if manifests_a:
            try:
                manifest_a = json.loads(manifests_a[0].read_text(encoding="utf-8"))
            except (OSError, ValueError):
                manifest_a = {}
        manifest_source_a = manifest_a.get("source") if isinstance(manifest_a.get("source"),
                                                                    list) else []
        deps_a = manifest_a.get("deps") if isinstance(manifest_a.get("deps"), list) else []
        obj_path_a = case_a / "out" / "warm.obj"
        cold_bytes_a = obj_path_a.read_bytes() if obj_path_a.is_file() else b""
        check("pp manifest cold native stores stat-keyed dependency manifest",
              cold_a[0].returncode == 0 and bool(cold_a[2])
              and cold_a[2][-1].get("route") == "gpu_direct_ir"
              and cold_a[2][-1].get("cache_hit") is False
              and len(manifests_a) == 1 and manifest_a.get("complete") is True
              and bool(cl_prep_calls(cold_a[1]))
              and len(manifest_source_a) == 3
              and os.path.normcase(str(manifest_source_a[0])) == os.path.normcase(str(src_a))
              and int(manifest_source_a[1]) == src_stat_a.st_mtime_ns
              and int(manifest_source_a[2]) == src_stat_a.st_size
              and any(isinstance(d, list) and len(d) == 3
                      and pathlib.Path(str(d[0])).name == "pp_dep.hpp"
                      and int(d[1]) == hdr_stat_a.st_mtime_ns
                      and int(d[2]) == hdr_stat_a.st_size for d in deps_a),
              (cold_a[0].stderr, cold_a[1], cold_a[2], manifests_a, manifest_a))
        for entry in (work_a / "gpu2exe_obj_cache").iterdir() \
                if (work_a / "gpu2exe_obj_cache").is_dir() else []:
            if entry.is_dir():
                try:
                    (entry / "manifest.json").unlink()
                except OSError:
                    pass
        try:
            obj_path_a.unlink()
        except OSError:
            pass
        warm_a = compile_pp(case_a, work_a, "warm.jsonl", args_a, cfg_a, opts_a)
        check("pp manifest warm hit skips cl /P and reuses cached object",
              warm_a[0].returncode == 0 and not warm_a[1]
              and bool(warm_a[2]) and warm_a[2][-1].get("route") == "cached_obj"
              and warm_a[2][-1].get("cache_hit") is True
              and not cl_prep_calls(warm_a[1])
              and bool(cold_bytes_a) and obj_path_a.is_file()
              and obj_path_a.read_bytes() == cold_bytes_a,
              (warm_a[0].stderr, warm_a[1], warm_a[2], obj_path_a.exists()))

        # Header edit changes tracked (mtime_ns, size) and must rerun cl /P.
        hdr_a.write_text("int pp_dep = 123456789;\n", encoding="utf-8")
        st = hdr_a.stat()
        os.utime(hdr_a, (st.st_atime + 5, st.st_mtime + 5))
        hdr_run_a = compile_pp(case_a, work_a, "hdr.jsonl", args_a, cfg_a, opts_a)
        check("pp manifest header edit invalidates and reruns cl /P",
              hdr_run_a[0].returncode == 0 and bool(hdr_run_a[2])
              and hdr_run_a[2][-1].get("cache_hit") is False
              and hdr_run_a[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(hdr_run_a[1]))
              and not cl_compile_calls(hdr_run_a[1]),
              (hdr_run_a[0].stderr, hdr_run_a[1], hdr_run_a[2]))
        refreshed_a = compile_pp(case_a, work_a, "hdr_warm.jsonl", args_a, cfg_a, opts_a)
        check("pp manifest refreshed after invalidation hit",
              refreshed_a[0].returncode == 0 and not refreshed_a[1]
              and bool(refreshed_a[2])
              and refreshed_a[2][-1].get("route") == "cached_obj",
              (refreshed_a[0].stderr, refreshed_a[1], refreshed_a[2]))

        # Missing tracked header invalidates and removes the manifest.
        case_b, work_b, src_b, hdr_b, cfg_b, args_b, opts_b = make_pp_case("missing_hdr")
        cold_b = compile_pp(case_b, work_b, "cold.jsonl", args_b, cfg_b, opts_b)
        warm_b = compile_pp(case_b, work_b, "warm.jsonl", args_b, cfg_b, opts_b)
        hdr_b.unlink()
        miss_b = compile_pp(case_b, work_b, "missing.jsonl", args_b, cfg_b, opts_b)
        check("pp manifest missing header invalidates and reruns cl /P",
              cold_b[0].returncode == 0 and warm_b[0].returncode == 0
              and not warm_b[1] and bool(warm_b[2])
              and warm_b[2][-1].get("route") == "cached_obj"
              and miss_b[0].returncode == 0 and bool(miss_b[2])
              and miss_b[2][-1].get("cache_hit") is False
              and miss_b[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(miss_b[1]))
              and not pp_manifest_files(work_b),
              (cold_b[0].stderr, warm_b[1], miss_b[0].stderr, miss_b[1], miss_b[2],
               pp_manifest_files(work_b)))

        # Flag change changes the manifest key and must rerun cl /P.
        case_c, work_c, src_c, hdr_c, cfg_c, args_c, opts_c = make_pp_case("flag")
        cold_c = compile_pp(case_c, work_c, "cold.jsonl", args_c, cfg_c, opts_c)
        warm_c = compile_pp(case_c, work_c, "warm.jsonl", args_c, cfg_c, opts_c)
        flag_args_c = ["/nologo", "/c", "/Foout\\warm.obj", "/std:c++20", "/DPP_FLAG=2",
                       "src/warm.cpp"]
        miss_c = compile_pp(case_c, work_c, "flag.jsonl", flag_args_c, cfg_c, opts_c)
        check("pp manifest flag change invalidates and reruns cl /P",
              cold_c[0].returncode == 0 and warm_c[0].returncode == 0
              and not warm_c[1] and bool(warm_c[2])
              and warm_c[2][-1].get("route") == "cached_obj"
              and miss_c[0].returncode == 0 and bool(miss_c[2])
              and miss_c[2][-1].get("cache_hit") is False
              and miss_c[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(miss_c[1])),
              (cold_c[0].stderr, warm_c[1], miss_c[0].stderr, miss_c[1], miss_c[2]))

        # Tool content stamp change changes the manifest key and must rerun cl /P.
        case_d, work_d, src_d, hdr_d, cfg_d, args_d, opts_d = make_pp_case("tool_stamp")
        cold_d = compile_pp(case_d, work_d, "cold.jsonl", args_d, cfg_d, opts_d)
        warm_d = compile_pp(case_d, work_d, "warm.jsonl", args_d, cfg_d, opts_d)
        cl_tool_d = h.tools / "cl.py"
        original_cl_tool = cl_tool_d.read_bytes()
        miss_d = None
        try:
            cl_tool_d.write_bytes(original_cl_tool + b"\n# pp tool stamp change\n")
            miss_d = compile_pp(case_d, work_d, "stamp.jsonl", args_d, cfg_d, opts_d)
        finally:
            cl_tool_d.write_bytes(original_cl_tool)
        check("pp manifest tool-stamp change invalidates and reruns cl /P",
              miss_d is not None
              and cold_d[0].returncode == 0 and warm_d[0].returncode == 0
              and not warm_d[1] and bool(warm_d[2])
              and warm_d[2][-1].get("route") == "cached_obj"
              and miss_d[0].returncode == 0 and bool(miss_d[2])
              and miss_d[2][-1].get("cache_hit") is False
              and miss_d[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(miss_d[1])),
              (cold_d[0].stderr, warm_d[1], miss_d[0].stderr, miss_d[1], miss_d[2]))

        # GPU2EXE_PP_CACHE=0 disables only the stat manifest shortcut; the content-hash
        # object cache hit path stays available.
        case_e, work_e, src_e, hdr_e, cfg_e, args_e, opts_e = make_pp_case("disable_env")
        cold_e = compile_pp(case_e, work_e, "cold.jsonl", args_e, cfg_e, opts_e)
        warm_e = compile_pp(case_e, work_e, "warm.jsonl", args_e, cfg_e, opts_e)
        for manifest in pp_manifest_files(work_e):
            try:
                manifest.unlink()
            except OSError:
                pass
        disable_e = compile_pp(case_e, work_e, "off.jsonl", args_e, cfg_e, opts_e,
                               env_extra={"GPU2EXE_PP_CACHE": "0"})
        disable_alias_e = compile_pp(case_e, work_e, "off_alias.jsonl", args_e, cfg_e, opts_e,
                                     env_extra={"GPU2EXE_PREPROCESS_CACHE": "0"})
        disable_obj_e = compile_pp(case_e, work_e, "off_obj.jsonl", args_e, cfg_e, opts_e,
                                   env_extra={"GPU2EXE_OBJ_CACHE": "0"})
        check("pp disable env skips shortcut but keeps object-cache hits",
              cold_e[0].returncode == 0 and warm_e[0].returncode == 0
              and not warm_e[1] and bool(warm_e[2])
              and warm_e[2][-1].get("route") == "cached_obj"
              and disable_e[0].returncode == 0 and not disable_e[1] and bool(disable_e[2])
              and disable_e[2][-1].get("cache_hit") is True
              and disable_e[2][-1].get("route") == "cached_obj"
              and disable_alias_e[0].returncode == 0 and not disable_alias_e[1]
              and bool(disable_alias_e[2])
              and disable_alias_e[2][-1].get("cache_hit") is True
              and disable_alias_e[2][-1].get("route") == "cached_obj"
              and disable_obj_e[0].returncode == 0 and bool(disable_obj_e[2])
              and disable_obj_e[2][-1].get("cache_hit") is False
              and disable_obj_e[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(disable_obj_e[1])),
              (cold_e[0].stderr, warm_e[1], disable_e[0].stderr, disable_e[1], disable_e[2],
               disable_alias_e[0].stderr, disable_alias_e[1], disable_alias_e[2],
               disable_obj_e[0].stderr, disable_obj_e[1], disable_obj_e[2]))

        # With the manifest shortcut disabled and no content-hash entry, cl /P runs.
        case_f, work_f, src_f, hdr_f, cfg_f, args_f, opts_f = make_pp_case("disable_manifest_only")
        cold_f = compile_pp(case_f, work_f, "cold.jsonl", args_f, cfg_f, opts_f)
        shutil.rmtree(work_f / "gpu2exe_obj_cache", ignore_errors=True)
        disable_f = compile_pp(case_f, work_f, "off.jsonl", args_f, cfg_f, opts_f,
                               env_extra={"GPU2EXE_PP_CACHE": "0"})
        check("pp disable env skips manifest when content cache is absent",
              cold_f[0].returncode == 0 and bool(pp_manifest_files(work_f))
              and disable_f[0].returncode == 0 and bool(disable_f[2])
              and disable_f[2][-1].get("cache_hit") is False
              and disable_f[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(disable_f[1])),
              (cold_f[0].stderr, disable_f[0].stderr, disable_f[1], disable_f[2],
               pp_manifest_files(work_f)))

        # The preprocess-manifest fast path verifies the cached object's sha256.
        case_s, work_s, src_s, hdr_s, cfg_s, args_s, opts_s = make_pp_case("object_sha")
        cold_s = compile_pp(case_s, work_s, "cold.jsonl", args_s, cfg_s, opts_s)
        obj_s = work_s / "out" / "warm.obj"
        cached_objs_s = list((work_s / "gpu2exe_obj_cache").glob("*/object.obj")) \
            if (work_s / "gpu2exe_obj_cache").is_dir() else []
        if cached_objs_s:
            data_s = cached_objs_s[0].read_bytes()
            cached_objs_s[0].write_bytes(b"X" + data_s[1:])
            entry_manifest_s = cached_objs_s[0].parent / "manifest.json"
            if entry_manifest_s.is_file():
                entry_manifest_s.unlink()
        if obj_s.is_file():
            obj_s.unlink()
        tampered_s = compile_pp(case_s, work_s, "tampered.jsonl", args_s, cfg_s, opts_s)
        check("pp manifest object sha mismatch invalidates and reruns cl /P",
              cold_s[0].returncode == 0 and bool(cached_objs_s)
              and tampered_s[0].returncode == 0 and bool(tampered_s[2])
              and tampered_s[2][-1].get("cache_hit") is False
              and tampered_s[2][-1].get("route") != "cached_obj"
              and bool(cl_prep_calls(tampered_s[1])),
              (cold_s[0].stderr, tampered_s[0].stderr, tampered_s[1], tampered_s[2]))

        # --- 4c. Warm-hit daemon: disk manifest reload, sidecar cache, invalidation, stop. ---
        def daemon_control(flag):
            return subprocess.run([str(DRIVER), flag], cwd=str(base),
                                  env=h.env({"GPU2EXE_DRIVER_DAEMON": "0"}),
                                  capture_output=True, text=True, errors="replace", timeout=20)

        try:
            daemon_control("--internal-daemon-stop")
            case_g, work_g, src_g, hdr_g, cfg_g, args_g, opts_g = make_pp_case("daemon_hot")
            daemon_env = {"GPU2EXE_DRIVER_DAEMON": "1"}
            cold_g = compile_pp(case_g, work_g, "cold.jsonl", args_g, cfg_g, opts_g,
                                env_extra=daemon_env)
            check("daemon cold request falls back to normal compile",
                  cold_g[0].returncode == 0 and bool(cold_g[2])
                  and cold_g[2][-1].get("route") == "gpu_direct_ir"
                  and cold_g[2][-1].get("cache_hit") is False
                  and bool(cl_prep_calls(cold_g[1]))
                  and len(pp_manifest_files(work_g)) == 1,
                  (cold_g[0].stderr, cold_g[1], cold_g[2], pp_manifest_files(work_g)))
            sidecar_g = work_g / "gpu2exe_obj_cache" / ".tool_hash_cache.json"
            try:
                sidecar_g.unlink()
            except OSError:
                pass
            warm_g = compile_pp(case_g, work_g, "warm.jsonl", args_g, cfg_g, opts_g,
                                env_extra=daemon_env)
            check("daemon warm hit reuses in-RAM sidecar and records cached_obj",
                  warm_g[0].returncode == 0 and not warm_g[1]
                  and bool(warm_g[2]) and warm_g[2][-1].get("route") == "cached_obj"
                  and warm_g[2][-1].get("cache_hit") is True
                  and not sidecar_g.exists(),
                  (warm_g[0].stderr, warm_g[1], warm_g[2], sidecar_g.exists()))
            obj_root_g = work_g / "gpu2exe_obj_cache"
            for manifest in pp_manifest_files(work_g):
                try:
                    manifest.unlink()
                except OSError:
                    pass
            for entry in obj_root_g.iterdir() if obj_root_g.is_dir() else []:
                if entry.is_dir():
                    try:
                        (entry / "manifest.json").unlink()
                    except OSError:
                        pass
            try:
                sidecar_g.unlink()
            except OSError:
                pass
            hot_g = compile_pp(case_g, work_g, "hot.jsonl", args_g, cfg_g, opts_g,
                               env_extra=daemon_env)
            check("daemon warm hit reloads pp manifest from disk and misses after eviction",
                  hot_g[0].returncode == 0 and bool(hot_g[1])
                  and bool(hot_g[2]) and hot_g[2][-1].get("cache_hit") is False
                  and hot_g[2][-1].get("route") != "cached_obj"
                  and bool(pp_manifest_files(work_g)),
                  (hot_g[0].stderr, hot_g[1], hot_g[2], pp_manifest_files(work_g),
                   sidecar_g.exists()))
            hdr_g.write_text("int pp_dep = 987654321;\n", encoding="utf-8")
            st_g = hdr_g.stat()
            os.utime(hdr_g, (st_g.st_atime + 5, st_g.st_mtime + 5))
            edit_g = compile_pp(case_g, work_g, "edit.jsonl", args_g, cfg_g, opts_g,
                                env_extra=daemon_env)
            check("daemon header edit invalidates cached manifest and reruns cl /P",
                  edit_g[0].returncode == 0 and bool(edit_g[2])
                  and edit_g[2][-1].get("cache_hit") is False
                  and edit_g[2][-1].get("route") != "cached_obj"
                  and bool(cl_prep_calls(edit_g[1])),
                  (edit_g[0].stderr, edit_g[1], edit_g[2]))
            try:
                sidecar_g.unlink()
            except OSError:
                pass
            bypass_g = compile_pp(case_g, work_g, "bypass.jsonl", args_g, cfg_g, opts_g,
                                  env_extra={"GPU2EXE_DRIVER_DAEMON": "0"})
            check("GPU2EXE_DRIVER_DAEMON=0 bypasses daemon and runs in-process",
                  bypass_g[0].returncode == 0 and not bypass_g[1]
                  and bool(bypass_g[2]) and bypass_g[2][-1].get("route") == "cached_obj"
                  and sidecar_g.is_file(),
                  (bypass_g[0].stderr, bypass_g[1], bypass_g[2], sidecar_g.exists()))
            stop_g = daemon_control("--internal-daemon-stop")
            status_after = daemon_control("--internal-daemon-status")
            restart_g = compile_pp(case_g, work_g, "restart.jsonl", args_g, cfg_g, opts_g,
                                   env_extra=daemon_env)
            status_restart = daemon_control("--internal-daemon-status")
            check("daemon clean stop and automatic restart on next request",
                  stop_g.returncode == 0 and status_after.returncode != 0
                  and restart_g[0].returncode == 0 and not restart_g[1]
                  and bool(restart_g[2]) and restart_g[2][-1].get("route") == "cached_obj"
                  and status_restart.returncode == 0,
                  (stop_g.returncode, stop_g.stderr, status_after.returncode,
                   restart_g[0].stderr, restart_g[1], restart_g[2],
                   status_restart.returncode, status_restart.stderr))

            # Daemon env state path must follow each client request, not stick to baseline.
            daemon_control("--internal-daemon-stop")
            for _ in range(100):
                if daemon_control("--internal-daemon-status").returncode != 0:
                    break
                time.sleep(0.02)
            daemon_var = tool_env.env_name("DRIVER_DAEMON")
            state_var = tool_env.env_name("DRIVER_STATE")

            def compile_pp_env_state(case, work, state_path, args, config, opts,
                                     env_extra):
                h.clear()
                h.write_config(config)
                cmd = [
                    str(DRIVER),
                    "--gpu2exe", str(h.tools / "gpu2exe.py"),
                    "--front", str(h.tools / "front.py"),
                    "--front-gpu", str(h.tools / "front_gpu.py"),
                    "--cl", str(h.tools / "cl.py"),
                    "--no-guard",
                    "--work-dir", str(work),
                ] + list(opts) + list(args)
                proc = subprocess.run(cmd, cwd=str(case), env=h.env(env_extra),
                                      capture_output=True, text=True, errors="replace",
                                      timeout=60)
                records = []
                if state_path.is_file():
                    records = [json.loads(ln) for ln in
                               state_path.read_text(encoding="utf-8").splitlines()
                               if ln.strip()]
                return proc, h.read_log(), records

            env_case, env_work, _, _, env_cfg, env_args, env_opts = \
                make_pp_case("daemon_env_state")
            env_cold_state = env_case / "env_cold_state.jsonl"
            env_warm1_state = env_case / "env_warm1_state.jsonl"
            env_warm2_state = env_case / "env_warm2_state.jsonl"
            for state_p in (env_cold_state, env_warm1_state, env_warm2_state):
                if state_p.exists():
                    state_p.unlink()
            env_cold_run = compile_pp_env_state(
                env_case, env_work, env_cold_state, env_args, env_cfg, env_opts,
                {daemon_var: "1", state_var: str(env_cold_state)})
            env_warm1_run = compile_pp_env_state(
                env_case, env_work, env_warm1_state, env_args, env_cfg, env_opts,
                {daemon_var: "1", state_var: str(env_warm1_state)})
            env_warm2_run = compile_pp_env_state(
                env_case, env_work, env_warm2_state, env_args, env_cfg, env_opts,
                {daemon_var: "1", state_var: str(env_warm2_state)})
            env_cold_after = [json.loads(ln) for ln in
                              env_cold_state.read_text(encoding="utf-8").splitlines()
                              if ln.strip()] if env_cold_state.is_file() else []
            env_warm1_after = [json.loads(ln) for ln in
                               env_warm1_state.read_text(encoding="utf-8").splitlines()
                               if ln.strip()] if env_warm1_state.is_file() else []
            check("daemon env state path follows client DRIVER_STATE per request",
                  env_cold_run[0].returncode == 0 and bool(env_cold_run[2])
                  and env_cold_run[2][-1].get("route") == "gpu_direct_ir"
                  and env_cold_run[2][-1].get("cache_hit") is False
                  and env_warm1_run[0].returncode == 0 and not env_warm1_run[1]
                  and len(env_warm1_run[2]) == 1
                  and env_warm1_run[2][-1].get("route") == "cached_obj"
                  and env_warm1_run[2][-1].get("cache_hit") is True
                  and env_warm2_run[0].returncode == 0 and not env_warm2_run[1]
                  and len(env_warm2_run[2]) == 1
                  and env_warm2_run[2][-1].get("route") == "cached_obj"
                  and env_warm2_run[2][-1].get("cache_hit") is True
                  and len(env_cold_after) == len(env_cold_run[2])
                  and len(env_warm1_after) == len(env_warm1_run[2]),
                  (env_cold_run[0].stderr, env_warm1_run[0].stderr,
                   env_warm1_run[1], env_warm1_run[2], env_warm2_run[0].stderr,
                   env_warm2_run[1], env_warm2_run[2],
                   len(env_cold_after), len(env_warm1_after)))

            env_baseline_run = compile_pp_env_state(
                env_case, env_work, env_cold_state, env_args, env_cfg, env_opts,
                {daemon_var: "1", state_var: str(env_cold_state)})
            env_warm2_after = [json.loads(ln) for ln in
                               env_warm2_state.read_text(encoding="utf-8").splitlines()
                               if ln.strip()] if env_warm2_state.is_file() else []
            check("daemon env state restores baseline path after warm request",
                  env_baseline_run[0].returncode == 0 and not env_baseline_run[1]
                  and len(env_baseline_run[2]) == len(env_cold_run[2]) + 1
                  and env_baseline_run[2][-1].get("route") == "cached_obj"
                  and env_baseline_run[2][-1].get("cache_hit") is True
                  and env_warm2_after == env_warm2_run[2],
                  (env_baseline_run[0].stderr, env_baseline_run[1],
                   len(env_baseline_run[2]), len(env_cold_run[2]),
                   env_baseline_run[2][-1] if env_baseline_run[2] else None,
                   len(env_warm2_after), len(env_warm2_run[2])))

            # F3: a post-send daemon failure must not fall back in-process and duplicate commits.
            daemon_control("--internal-daemon-stop")
            for _ in range(100):
                if daemon_control("--internal-daemon-status").returncode != 0:
                    break
                time.sleep(0.02)
            fake_pipe = _daemon_pipe_name_for_test(DRIVER)
            fake_state = case_g / "postsend.jsonl"
            try:
                fake_state.unlink()
            except OSError:
                pass
            got_request = threading.Event()
            fake_result = {}
            fake_thread = threading.Thread(
                target=_fake_daemon_once,
                args=(fake_pipe, fake_state, got_request, fake_result),
                daemon=True)
            fake_thread.start()
            deadline = time.time() + 5.0
            while time.time() < deadline and not fake_result.get("created") and "error" not in fake_result:
                time.sleep(0.01)
            ps_proc = subprocess.CompletedProcess(
                [], -99, "", "fake pipe did not start: %r" % (fake_result,))
            ps_calls, ps_records = [], []
            if fake_result.get("created"):
                ps_proc, ps_calls, ps_records = compile_pp(
                    case_g, work_g, "postsend.jsonl", args_g, cfg_g, opts_g,
                    env_extra={"GPU2EXE_DRIVER_DAEMON": "1"})
                got_request.wait(timeout=5.0)
            fake_thread.join(timeout=2.0)
            check("daemon post-send response loss reports error without in-process fallback",
                  fake_result.get("created") is True and fake_result.get("connected") is True
                  and fake_result.get("committed") is True and fake_result.get("requests") == 1
                  and ps_proc.returncode == 1
                  and "after being sent" in ps_proc.stderr
                  and not ps_calls
                  and len(ps_records) == 1 and ps_records[0].get("fake_commit") is True,
                  (fake_result, ps_proc.returncode, ps_proc.stderr, ps_calls, ps_records))
        finally:
            daemon_control("--internal-daemon-stop")

        # --- 5. Parallel multi-source parity (jobs, batches, PCH, failures). ---
        def wipe_parallel(case_dir, keep_work=False):
            if not keep_work:
                shutil.rmtree(case_dir / "work", ignore_errors=True)
            shutil.rmtree(case_dir / "out", ignore_errors=True)
            for p in ("state.jsonl",):
                try:
                    (case_dir / p).unlink()
                except OSError:
                    pass

        def make_parallel_case(name, source_files):
            case_dir = base / ("par_" + name)
            (case_dir / "src").mkdir(parents=True)
            for fname, text in source_files.items():
                (case_dir / "src" / fname).write_text(text, encoding="utf-8")
            return case_dir

        def out_files(case_dir):
            out = case_dir / "out"
            if not out.is_dir():
                return []
            return sorted(p.name for p in out.iterdir() if p.is_file())

        def parallel_parity(name, source_files, cl_args, driver_opts, config=None,
                            use_cache=False):
            case_dir = make_parallel_case(name, source_files)
            work = case_dir / "work"
            state = case_dir / "state.jsonl"
            wipe_parallel(case_dir)
            py_proc, py_calls, py_recs = h.compile(
                "python", case_dir, state, list(cl_args), config=config,
                driver_opts=driver_opts, work_dir=work, use_cache=use_cache)
            py_calls_norm = canonicalize_parallel_calls(normalize_calls(py_calls))
            py_recs_norm = sorted([normalize_record(r) for r in py_recs],
                                  key=lambda r: r.get("key", ""))
            py_out = out_files(case_dir)
            wipe_parallel(case_dir)
            nv_proc, nv_calls, nv_recs = h.compile(
                "native", case_dir, state, list(cl_args), config=config,
                driver_opts=driver_opts, work_dir=work, use_cache=use_cache)
            nv_calls_norm = canonicalize_parallel_calls(normalize_calls(nv_calls))
            nv_recs_norm = sorted([normalize_record(r) for r in nv_recs],
                                  key=lambda r: r.get("key", ""))
            nv_out = out_files(case_dir)
            check("parallel %s rc" % name,
                  nv_proc.returncode == py_proc.returncode == 0,
                  "py=%s nv=%s stderr=%s" % (py_proc.returncode, nv_proc.returncode,
                                             nv_proc.stderr))
            check("parallel %s output objects" % name, nv_out == py_out and bool(nv_out),
                  (py_out, nv_out))
            check("parallel %s tool calls" % name,
                  sorted(py_calls_norm, key=lambda r: json.dumps(r, sort_keys=True))
                  == sorted(nv_calls_norm, key=lambda r: json.dumps(r, sort_keys=True)),
                  "python=%r native=%r" % (py_calls_norm, nv_calls_norm))
            check("parallel %s records" % name, nv_recs_norm == py_recs_norm,
                  "python=%r native=%r" % (py_recs_norm, nv_recs_norm))
            check("parallel %s stdout" % name,
                  sorted_lines(nv_proc.stdout) == sorted_lines(py_proc.stdout),
                  (py_proc.stdout, nv_proc.stdout))
            check("parallel %s stderr" % name,
                  sorted_lines(nv_proc.stderr) == sorted_lines(py_proc.stderr),
                  (py_proc.stderr, nv_proc.stderr))
            return case_dir, py_recs_norm, nv_recs_norm

        cpp_files = {"a.cpp": "int a() { return 1; }\n",
                     "b.cpp": "int b() { return 2; }\n",
                     "c.cpp": "int c() { return 3; }\n"}
        parallel_parity(
            "cpp_direct_ir",
            cpp_files,
            ["/nologo", "/c", "/Foout\\", "/std:c++20",
             "src/a.cpp", "src/b.cpp", "src/c.cpp"],
            ["--direct-ir", "--jobs", "2", "--from-ir-batch-max", "1"])
        parallel_parity(
            "c_batch",
            {"a.c": "int a(void) { return 1; }\n",
             "b.c": "int b(void) { return 2; }\n",
             "c.c": "int c(void) { return 3; }\n"},
            ["/nologo", "/c", "/Foout\\", "src/a.c", "src/b.c", "src/c.c"],
            ["--jobs", "2"])
        parallel_parity(
            "c_batch_fail_named",
            {"good.c": "int good(void) { return 1; }\n",
             "bad.c": "int bad(void) { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "src/good.c", "src/bad.c"],
            ["--jobs", "2"],
            config={"gpu2exe": {"fail_names": ["bad.c"]}})
        parallel_parity(
            "direct_ir_fail_from_ir",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--direct-ir", "--jobs", "2", "--from-ir-batch-max", "1"],
            config={"gpu2exe": {"fail_from_ir": True}})
        batch_args = ["/nologo", "/c", "/Foout\\", "/std:c++20",
                      "src/a.cpp", "src/b.cpp", "src/c.cpp"]
        batch_opts = ["--direct-ir", "--jobs", "3", "--from-ir-batch-wait-ms", "2000"]
        _, _, nv_ir_batch_recs = parallel_parity(
            "direct_ir_batch", cpp_files, batch_args, batch_opts)
        nv_ir_batch_calls = [c for c in h.read_log() if c.get("tool") == "gpu2exe"]
        check("parallel direct_ir_batch uses one --from-ir-list invocation",
              len(nv_ir_batch_calls) == 1
              and "--from-ir-list" in nv_ir_batch_calls[0]["argv"]
              and "--from-ir-status" in nv_ir_batch_calls[0]["argv"]
              and all(rec.get("route") == "gpu_direct_ir"
                      and rec.get("status") == "GPU_PASS" for rec in nv_ir_batch_recs),
              (nv_ir_batch_calls, nv_ir_batch_recs))

        batch_fail_pre = {
            "a.cpp": '#line 1 "a.cpp"\nint marker_batch_a;\n',
            "b.cpp": '#line 1 "b.cpp"\nint marker_batch_bad_b;\n',
            "c.cpp": '#line 1 "c.cpp"\nint marker_batch_c;\n',
        }
        batch_fail_cfg = {
            "cl": {"preprocess_by_source": batch_fail_pre},
            "gpu2exe": {"fail_from_ir_contains": ["marker_batch_bad_b"]},
        }
        _, _, nv_ir_batch_fail_recs = parallel_parity(
            "direct_ir_batch_fail", cpp_files, batch_args, batch_opts,
            config=batch_fail_cfg)
        nv_ir_batch_fail_calls = [c for c in h.read_log() if c.get("tool") == "gpu2exe"]
        check("parallel direct_ir_batch failure isolates per-item fallback",
              len(nv_ir_batch_fail_calls) == 1
              and "--from-ir-list" in nv_ir_batch_fail_calls[0]["argv"]
              and len([r for r in nv_ir_batch_fail_recs
                       if r.get("route") == "gpu_direct_ir"]) == 2
              and len([r for r in nv_ir_batch_fail_recs
                       if r.get("route") == "msvc_fallback"
                       and r.get("reason") == "gpu2exe_failed"]) == 1,
              (nv_ir_batch_fail_calls, nv_ir_batch_fail_recs))

        gf_files = {
            "gf_a.cpp": "int gf_a() { return 1; }\n",
            "gf_bad.cpp": "int gf_bad() { return 2; }\n",
            "gf_c.cpp": "int gf_c() { return 3; }\n",
        }
        gf_pre = {
            "gf_a.cpp": '#line 1 "gf_a.cpp"\nint marker_gf_a;\n',
            "gf_bad.cpp": '#line 1 "gf_bad.cpp"\nint marker_gf_bad;\n',
            "gf_c.cpp": '#line 1 "gf_c.cpp"\nint marker_gf_c;\n',
        }
        gf_cfg = {
            "cl": {"preprocess_by_source": gf_pre},
            "gpu2exe": {"fail_from_ir_contains": ["marker_gf_bad"]},
        }
        _, _, nv_gf_batch_recs = parallel_parity(
            "direct_ir_batch_gpu_front", gf_files,
            ["/nologo", "/c", "/Foout\\", "/std:c++20",
             "src/gf_a.cpp", "src/gf_bad.cpp", "src/gf_c.cpp"],
            ["--direct-ir", "--gpu-front", "--jobs", "3",
             "--from-ir-batch-wait-ms", "2000"], config=gf_cfg)
        check("parallel direct_ir_batch GPU-front fallback parity",
              len([r for r in nv_gf_batch_recs
                   if r.get("route") == "gpu_direct_ir"]) == 2
              and len([r for r in nv_gf_batch_recs
                       if r.get("route") == "gpu_cpp"
                       and r.get("front_fallback") == "gpu2exe_failed"]) == 1,
              nv_gf_batch_recs)

        parallel_parity(
            "direct_ir_batch_old_tool", cpp_files, batch_args, batch_opts,
            config={"gpu2exe": {"no_batch": True}})

        chunk_files = {"c%d.cpp" % i: "int c%d() { return %d; }\n" % (i, i)
                       for i in range(5)}
        chunk_dir = make_parallel_case("direct_ir_batch_chunks", chunk_files)
        chunk_args = (["/nologo", "/c", "/Foout\\", "/std:c++20"] +
                      ["src/c%d.cpp" % i for i in range(5)])
        wipe_parallel(chunk_dir)
        chunk_proc, chunk_calls, chunk_recs = h.compile(
            "native", chunk_dir, chunk_dir / "state.jsonl", chunk_args,
            driver_opts=["--direct-ir", "--jobs", "5", "--from-ir-batch-max", "2",
                         "--from-ir-batch-wait-ms", "2000"],
            work_dir=chunk_dir / "work")
        chunk_gpu = [c for c in chunk_calls if c.get("tool") == "gpu2exe"]
        chunk_batches = [c for c in chunk_gpu if "--from-ir-list" in c["argv"]]
        chunk_singles = [c for c in chunk_gpu if "--from-ir" in c["argv"]]
        check("native direct_ir_batch chunks by --from-ir-batch-max",
              chunk_proc.returncode == 0 and len(chunk_gpu) == 3
              and len(chunk_batches) == 2 and len(chunk_singles) == 1
              and len(chunk_recs) == 5
              and all(rec.get("route") == "gpu_direct_ir"
                      and rec.get("status") == "GPU_PASS" for rec in chunk_recs)
              and all((chunk_dir / "out" / ("c%d.obj" % i)).is_file()
                      for i in range(5)),
              (chunk_proc.returncode, chunk_proc.stderr, chunk_gpu, chunk_recs))

        to_files = {"a.cpp": "int a() { return 1; }\n",
                    "b.cpp": "int b() { return 2; }\n",
                    "c.cpp": "int c() { return 3; }\n"}
        to_dir = make_parallel_case("direct_ir_batch_timeout", to_files)
        wipe_parallel(to_dir)
        to_proc, to_calls, to_recs = h.compile(
            "native", to_dir, to_dir / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "/std:c++20",
             "src/a.cpp", "src/b.cpp", "src/c.cpp"],
            config={"gpu2exe": {"timeout_after": 1, "timeout_sleep_ms": 2000}},
            driver_opts=["--direct-ir", "--jobs", "3",
                         "--from-ir-batch-wait-ms", "2000",
                         "--gpu-timeout", "0.4"],
            work_dir=to_dir / "work")
        to_gpu = [c for c in to_calls if c.get("tool") == "gpu2exe"]
        to_passed = [r for r in to_recs if r.get("route") == "gpu_direct_ir"]
        to_timed = [r for r in to_recs if r.get("reason") == "gpu2exe_timeout"]
        check("native direct_ir_batch timeout salvages completed status lines",
              to_proc.returncode == 0 and len(to_gpu) == 1
              and "--from-ir-list" in to_gpu[0]["argv"]
              and len(to_recs) == 3 and len(to_passed) == 1 and len(to_timed) == 2
              and all(r.get("route") == "msvc_fallback" for r in to_timed)
              and all((to_dir / "out" / n).is_file()
                      for n in ("a.obj", "b.obj", "c.obj")),
              (to_proc.returncode, to_proc.stderr, to_gpu, to_recs))

        esc_files = {"esc_a.cpp": "int esc_a() { return 1; }\n",
                     "esc_b.cpp": "int esc_b() { return 2; }\n"}
        esc_dir = make_parallel_case("direct_ir_batch_escape", esc_files)
        esc_msg = ("gpu2exe: out of memory bad" + chr(92) + "slash" + chr(9) +
                   "line" + chr(13) + chr(10) + "next")
        wipe_parallel(esc_dir)
        esc_proc, esc_calls, esc_recs = h.compile(
            "native", esc_dir, esc_dir / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "/std:c++20",
             "src/esc_a.cpp", "src/esc_b.cpp"],
            config={"gpu2exe": {"fail_from_ir": True,
                                "fail_from_ir_message": esc_msg}},
            driver_opts=["--direct-ir", "--jobs", "2", "--strict",
                         "--from-ir-batch-wait-ms", "2000"],
            work_dir=esc_dir / "work")
        esc_gpu = [c for c in esc_calls if c.get("tool") == "gpu2exe"]
        esc_stderr = esc_proc.stderr.replace(chr(13), "")
        esc_expected = ("bad" + chr(92) + "slash" + chr(9) + "line")
        check("native direct_ir_batch unescapes status messages",
              esc_proc.returncode != 0 and len(esc_gpu) == 1
              and "--from-ir-list" in esc_gpu[0]["argv"]
              and len(esc_recs) == 2
              and all(r.get("route") == "failed"
                      and r.get("status") == "COMPILE_FAIL"
                      and r.get("reason") == "gpu2exe_oom" for r in esc_recs)
              and esc_expected in esc_stderr
              and "next" in esc_stderr
              and "bad" + chr(92) + chr(92) + "slash" not in esc_stderr
              and "line" + chr(92) + "r" not in esc_stderr
              and "line" + chr(92) + "nnext" not in esc_stderr,
              (esc_proc.returncode, esc_proc.stderr, esc_gpu, esc_recs))

        parallel_parity(
            "c_limit_batch_fail",
            {"good.c": "int good(void) { return 1; }\n",
             "limit.c": "int limit_fn(void) { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "src/good.c", "src/limit.c"],
            ["--jobs", "2"],
            config={"gpu2exe": {"fail_text_by_name": {
                "limit.c": "gpu2exe: error: {tu}: in function 'f92': "
                           "the code is nested too deeply"}}})
        parallel_parity(
            "pch_cold",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--pch", "--jobs", "2"])
        parallel_parity(
            "pch_emit_fail",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--pch", "--jobs", "2"],
            config={"front": {"fail_emit_pch": True}})

        def pch_cluster_assets(labels, delay_ms=0, fail_contains=None):
            files = {}
            pre_by_src = {}
            cl_args = ["/nologo", "/c", "/Foout\\", "/std:c++20"]
            for label in labels:
                header = "cluster_%s.hpp" % label
                decl = ("int cluster_%s_decl_0 = 1;\n"
                        "int cluster_%s_decl_1 = 2;\n" % (label.upper(), label.upper()))
                for side in ("a", "b"):
                    fname = "c_%s_%s.cpp" % (label, side)
                    stem = fname[:-4]
                    files[fname] = "int %s_fn() { return 1; }\n" % stem
                    cl_args.append("src/" + fname)
                    pre_by_src[fname] = (
                        '#line 1 "%s"\n#line 1 "%s"\n%s#line 2 "%s"\n'
                        "int %s_body = %d;\n"
                        % (fname, header, decl, fname, stem, 1 if side == "a" else 2)
                    )
            front_cfg = {"emit_delay_ms": delay_ms}
            if fail_contains:
                front_cfg["fail_emit_contains"] = fail_contains
            config = {"cl": {"preprocess_by_source": pre_by_src}, "front": front_cfg}
            return files, cl_args, config

        labels4 = ["alpha", "bravo", "charl", "delta"]
        files4, cl_args4, cfg4 = pch_cluster_assets(labels4, delay_ms=40)
        parallel_parity("pch_multi_cluster", files4, cl_args4,
                        ["--pch", "--jobs", "4", "--direct-ir", "--from-ir-batch-max", "1"],
                        config=cfg4)

        files2, cl_args2, cfg2 = pch_cluster_assets(
            ["alpha", "bravo"], delay_ms=0, fail_contains="cluster_BRAVO")
        _, _, nv_sel_recs = parallel_parity(
            "pch_selective_fail", files2, cl_args2,
            ["--pch", "--jobs", "2", "--direct-ir", "--from-ir-batch-max", "1"],
            config=cfg2)
        alpha_recs = [r for r in nv_sel_recs if "c_alpha_" in r.get("tu", "")]
        bravo_recs = [r for r in nv_sel_recs if "c_bravo_" in r.get("tu", "")]
        check("parallel pch selective emit failure keeps healthy cluster",
              len(alpha_recs) == 2 and all(r.get("pch_used") is True for r in alpha_recs),
              alpha_recs)
        check("parallel pch selective emit failure falls back for failed cluster",
              len(bravo_recs) == 2
              and all("pch_used" not in r and r.get("route") == "gpu_direct_ir"
                      for r in bravo_recs),
              bravo_recs)

        # Native staged parallel emit: four clusters with a delay must overlap and use
        # private attempt directories.
        overlap_dir = make_parallel_case("pch_parallel_overlap", files4)
        overlap_work = overlap_dir / "work"
        overlap_state = overlap_dir / "state.jsonl"
        wipe_parallel(overlap_dir)
        ov_proc, ov_calls, ov_recs = h.compile(
            "native", overlap_dir, overlap_state, list(cl_args4), config=cfg4,
            driver_opts=["--pch", "--jobs", "4", "--direct-ir"], work_dir=overlap_work,
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "8192"})
        emits = [c for c in ov_calls if c.get("tool") == "emit_trace"]
        starts = [c for c in emits if c.get("event") == "start"]
        events = []
        for rec in emits:
            events.append((float(rec.get("ts", 0.0)),
                           0 if rec.get("event") == "end" else 1))
        events.sort()
        active = 0
        peak = 0
        for _ts, kind in events:
            if kind == 1:
                active += 1
                peak = max(peak, active)
            else:
                active = max(0, active - 1)
        check("parallel pch native emits all clusters concurrently",
              ov_proc.returncode == 0 and len(starts) == 4 and peak >= 2
              and all(r.get("pch_used") is True for r in ov_recs),
              (ov_proc.returncode, ov_proc.stderr, len(starts), peak))
        check("parallel pch native uses private attempt dirs",
              len(set(c.get("input") for c in starts)) == 4
              and len(set(c.get("output") for c in starts)) == 4,
              starts)

        parallel_parity(
            "cache_cold_parallel",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"},
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"],
            ["--direct-ir", "--jobs", "2", "--from-ir-batch-max", "1"], use_cache=True)

        # PCH warm cache cross-compat: Python cold emits snapshot, both warm hits reuse it.
        pch_dir = make_parallel_case(
            "pch_warm_cross",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"})
        pch_work = pch_dir / "work"
        pch_state = pch_dir / "state.jsonl"
        pch_args = ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"]
        pch_opts = ["--pch", "--jobs", "2"]
        wipe_parallel(pch_dir)
        h.compile("python", pch_dir, pch_state, pch_args, driver_opts=pch_opts,
                  work_dir=pch_work)
        try:
            pch_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pch_dir / "out", ignore_errors=True)
        py_warm_pch = h.compile("python", pch_dir, pch_state, pch_args, driver_opts=pch_opts,
                                work_dir=pch_work)
        py_warm_recs_norm = sorted([normalize_record(r) for r in py_warm_pch[2]],
                                   key=lambda r: r.get("key", ""))
        try:
            pch_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pch_dir / "out", ignore_errors=True)
        nv_warm_pch = h.compile("native", pch_dir, pch_state, pch_args, driver_opts=pch_opts,
                                work_dir=pch_work)
        nv_warm_recs_norm = sorted([normalize_record(r) for r in nv_warm_pch[2]],
                                   key=lambda r: r.get("key", ""))
        check("parallel pch warm rc/records",
              nv_warm_pch[0].returncode == 0 and py_warm_pch[0].returncode == 0
              and nv_warm_recs_norm == py_warm_recs_norm
              and all(r.get("pch_used") is True and r.get("pch_cache_hit") is True
                      for r in nv_warm_recs_norm),
              "python=%r native=%r" % (py_warm_recs_norm, nv_warm_recs_norm))
        check("parallel pch warm calls",
              sorted(normalize_calls(nv_warm_pch[1]), key=lambda r: json.dumps(r, sort_keys=True))
              == sorted(normalize_calls(py_warm_pch[1]), key=lambda r: json.dumps(r, sort_keys=True)),
              (normalize_calls(py_warm_pch[1]), normalize_calls(nv_warm_pch[1])))

        # Parallel object-cache warm cross-compat (prefetch hits before thread pool starts).
        pc_dir = make_parallel_case(
            "cache_warm_cross",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n"})
        pc_work = pc_dir / "work"
        pc_state = pc_dir / "state.jsonl"
        pc_args = ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/a.cpp", "src/b.cpp"]
        pc_opts = ["--direct-ir", "--jobs", "2"]
        wipe_parallel(pc_dir)
        h.compile("python", pc_dir, pc_state, pc_args, driver_opts=pc_opts,
                  work_dir=pc_work, use_cache=True)
        try:
            pc_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pc_dir / "out", ignore_errors=True)
        py_warm_pc = h.compile("python", pc_dir, pc_state, pc_args, driver_opts=pc_opts,
                               work_dir=pc_work, use_cache=True)
        py_warm_pc_norm = sorted([normalize_record(r) for r in py_warm_pc[2]],
                                 key=lambda r: r.get("key", ""))
        try:
            pc_state.unlink()
        except OSError:
            pass
        shutil.rmtree(pc_dir / "out", ignore_errors=True)
        nv_warm_pc = h.compile("native", pc_dir, pc_state, pc_args, driver_opts=pc_opts,
                               work_dir=pc_work, use_cache=True)
        nv_warm_pc_norm = sorted([normalize_record(r) for r in nv_warm_pc[2]],
                                 key=lambda r: r.get("key", ""))
        check("parallel cache warm cross rc/records",
              nv_warm_pc[0].returncode == 0 and py_warm_pc[0].returncode == 0
              and nv_warm_pc_norm == py_warm_pc_norm
              and all(r.get("route") == "cached_obj" for r in nv_warm_pc_norm),
              "python=%r native=%r" % (py_warm_pc_norm, nv_warm_pc_norm))
        check("parallel cache warm cross no tool calls",
              not py_warm_pc[1] and not nv_warm_pc[1],
              (normalize_calls(py_warm_pc[1]), normalize_calls(nv_warm_pc[1])))

        # Work-steal / CPU-steal: execution validity (distribution is timing-dependent).
        ws_dir = make_parallel_case(
            "work_steal",
            {"a.cpp": "int a() { return 1; }\n", "b.cpp": "int b() { return 2; }\n",
             "c.cpp": "int c() { return 3; }\n"})
        ws_work = ws_dir / "work"
        ws_state = ws_dir / "state.jsonl"
        ws_args = ["/nologo", "/c", "/Foout\\", "/std:c++20",
                   "src/a.cpp", "src/b.cpp", "src/c.cpp"]
        ws_opts = ["--jobs", "2", "--work-steal", "--steal-min-bytes", "0"]
        wipe_parallel(ws_dir)
        ws_nv = h.compile("native", ws_dir, ws_state, ws_args, driver_opts=ws_opts,
                          work_dir=ws_work)
        ws_routes = [r.get("route") for r in ws_nv[2]]
        ws_objs = out_files(ws_dir)
        check("parallel work-steal rc/objects",
              ws_nv[0].returncode == 0 and len(ws_objs) == 3,
              (ws_nv[0].returncode, ws_nv[0].stderr, ws_objs))
        check("parallel work-steal valid routes",
              len(ws_routes) == 3 and all(r in ("gpu_cpp", "cpu_steal") for r in ws_routes),
              ws_nv[2])
        steal_recs = [r for r in ws_nv[2] if r.get("route") == "cpu_steal"]
        check("parallel work-steal actually steals at least one TU",
              bool(steal_recs) and all("tu_bytes" in r and r.get("reason") == "work_steal"
                                       for r in steal_recs),
              ws_nv[2])
        wipe_parallel(ws_dir)
        ws_py = h.compile("python", ws_dir, ws_state, ws_args, driver_opts=ws_opts,
                          work_dir=ws_work)
        check("parallel work-steal python comparison baseline",
              ws_py[0].returncode == 0 and len(out_files(ws_dir)) == 3,
              (ws_py[0].returncode, ws_py[0].stderr))

        # --- 5b. Native driver default path, Python oracle escape, manifest roles. ---
        default_help = subprocess.run([PY, str(PY_DRIVER), "--help"], cwd=str(ROOT),
                                      env=clean_env(), capture_output=True, text=True,
                                      errors="replace", timeout=60)
        check("python driver entry defaults to native driver",
              default_help.returncode == 0
              and "gpu2exe hybrid compiler driver" in default_help.stdout
              and "Reference implementation and full contract" in default_help.stdout,
              default_help.stdout[:300] + default_help.stderr[:200])
        oracle_help = subprocess.run([PY, str(PY_DRIVER), "--help"], cwd=str(ROOT),
                                     env=clean_env({"GPU2EXE_DRIVER": "python"}),
                                     capture_output=True, text=True, errors="replace", timeout=60)
        check("GPU2EXE_DRIVER=python selects Python oracle entry",
              oracle_help.returncode == 0
              and "Hybrid gpu2exe / MSVC compiler driver" in oracle_help.stdout
              and "Reference implementation and full contract" not in oracle_help.stdout,
              oracle_help.stdout[:200])

        bad_mode = subprocess.run([str(DRIVER), "--help"], cwd=str(ROOT),
                                  env=clean_env({"GPU2EXE_DRIVER": "bogus"}),
                                  capture_output=True, text=True, errors="replace", timeout=60)
        check("unknown GPU2EXE_DRIVER is rejected",
              bad_mode.returncode == 2 and "unknown GPU2EXE_DRIVER" in bad_mode.stderr,
              (bad_mode.returncode, bad_mode.stderr))

        esc_dir = base / "escape_case"
        (esc_dir / "src").mkdir(parents=True)
        (esc_dir / "work").mkdir()
        (esc_dir / "src" / "hello.c").write_text("int hello(void) { return 1; }\n",
                                                 encoding="utf-8")
        esc_state = esc_dir / "state.jsonl"
        esc_args = ["/nologo", "/c", "/Foout\\hello.obj", "src/hello.c"]
        py_esc_proc, py_esc_calls, py_esc_recs = h.compile(
            "python", esc_dir, esc_state, esc_args, work_dir=esc_dir / "work")
        try:
            esc_state.unlink()
        except OSError:
            pass
        nv_esc_proc, nv_esc_calls, nv_esc_recs = h.compile(
            "native", esc_dir, esc_state, esc_args, work_dir=esc_dir / "work",
            env_extra={"GPU2EXE_DRIVER": "python"})
        check("native driver GPU2EXE_DRIVER=python delegates to oracle",
              nv_esc_proc.returncode == py_esc_proc.returncode == 0
              and normalize_calls(nv_esc_calls) == normalize_calls(py_esc_calls)
              and [normalize_record(r) for r in nv_esc_recs]
              == [normalize_record(r) for r in py_esc_recs]
              and normalize_text(nv_esc_proc.stdout) == normalize_text(py_esc_proc.stdout),
              (nv_esc_proc.stderr, nv_esc_calls, py_esc_calls, nv_esc_recs, py_esc_recs))

        role_tool = r'''import pathlib, struct, sys
def write_coff(path):
    header = struct.pack("<HHIIIHH", 0x8664, 1, 0, 64, 1, 0, 0)
    section = bytearray(40); section[0:5] = b".data"
    struct.pack_into("<I", section, 16, 4); struct.pack_into("<I", section, 20, 60)
    struct.pack_into("<I", section, 36, 0xC0000040)
    data = header + bytes(section) + b"\0\0\0\0" + b"sym\0\0\0\0\0" + struct.pack("<IhHBB", 0, 1, 0, 2, 0) + b"\0\0\0\0"
    pathlib.Path(path).parent.mkdir(parents=True, exist_ok=True)
    pathlib.Path(path).write_bytes(data)
def main():
    argv = sys.argv[1:]
    out = argv[argv.index("-o") + 1] if "-o" in argv else None
    outdir = argv[argv.index("--outdir") + 1] if "--outdir" in argv else None
    if out is None and outdir:
        for arg in argv:
            if arg.lower().endswith((".c", ".cpp")):
                write_coff(pathlib.Path(outdir) / (pathlib.Path(arg).stem + ".o"))
        return 0
    if out:
        write_coff(out)
        return 0
    return 2
if __name__ == "__main__":
    sys.exit(main())
'''
        role_front = r'''import pathlib, sys
def main():
    argv = sys.argv[1:]
    if "--ir-bundle" in argv:
        pathlib.Path(argv[argv.index("--ir-bundle") + 1]).write_bytes(b"GXIRBND1" + b"x" * 32)
        return 0
    if "--all" in argv:
        pathlib.Path(argv[-1]).write_text("int role_translated;\n", encoding="utf-8")
        return 0
    return 0
if __name__ == "__main__":
    sys.exit(main())
'''
        bundle = base / "role_bundle"
        bundle.mkdir()
        shutil.copy2(DRIVER, bundle / "custom_driver.exe")
        (bundle / "role_tool.py").write_text(role_tool, encoding="utf-8")
        (bundle / "role_front.py").write_text(role_front, encoding="utf-8")
        (bundle / "role_front_cpu.py").write_text(role_front, encoding="utf-8")
        (bundle / "build-manifest.json").write_text(json.dumps({
            "tool_stem": "mytool",
            "roles": {
                "tool": "role_tool.py",
                "compiler": "role_tool.py",
                "driver": "custom_driver.exe",
                "front": "role_front.py",
                "front_cpu": "role_front_cpu.py",
                "rt_lib": "mytool_rt.lib",
            },
            "files": {},
        }), encoding="utf-8")
        role_case = base / "role_case"
        (role_case / "src").mkdir(parents=True)
        (role_case / "work").mkdir()
        (role_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        role_state = role_case / "state.jsonl"
        h.write_config({})
        role_env = h.env()
        role_env.pop("FAKE_TOOL_LOG", None)
        role_cmd = [
            str(bundle / "custom_driver.exe"), "--cl", str(h.tools / "cl.py"),
            "--state-file", str(role_state), "--work-dir", str(role_case / "work"),
            "--no-guard", "--no-obj-cache", "--direct-ir",
            "/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp",
        ]
        role_proc = subprocess.run(role_cmd, cwd=str(role_case), env=role_env,
                                   capture_output=True, text=True, errors="replace",
                                   timeout=60)
        role_recs = [json.loads(ln) for ln in role_state.read_text(encoding="utf-8").splitlines()
                     if ln.strip()] if role_state.is_file() else []
        check("runtime discovery uses build-manifest role names beside driver",
              role_proc.returncode == 0 and (role_case / "out" / "foo.obj").is_file()
              and bool(role_recs) and role_recs[-1].get("route") == "gpu_direct_ir",
              (role_proc.returncode, role_proc.stderr, role_recs))

        # GPU2EXE_FRONT_CPU env alias overrides front_cpu discovery.
        alias_case = base / "alias_case"
        (alias_case / "src").mkdir(parents=True)
        (alias_case / "work").mkdir()
        (alias_case / "src" / "foo.cpp").write_text("int foo() { return 1; }\n", encoding="utf-8")
        alias_state = alias_case / "state.jsonl"
        alias_cmd = [
            str(DRIVER), "--gpu2exe", str(h.tools / "gpu2exe.py"),
            "--cl", str(h.tools / "cl.py"), "--state-file", str(alias_state),
            "--work-dir", str(alias_case / "work"), "--no-guard", "--no-obj-cache",
            "--direct-ir", "/nologo", "/c", "/Foout\\foo.obj", "/std:c++20", "src/foo.cpp",
        ]
        h.write_config({})
        alias_env = h.env({"GPU2EXE_FRONT_CPU": str(h.tools / "front.py")})
        alias_proc = subprocess.run(alias_cmd, cwd=str(alias_case), env=alias_env,
                                    capture_output=True, text=True, errors="replace", timeout=60)
        alias_recs = [json.loads(ln) for ln in alias_state.read_text(encoding="utf-8").splitlines()
                      if ln.strip()] if alias_state.is_file() else []
        check("GPU2EXE_FRONT_CPU env override selects front_cpu tool",
              alias_proc.returncode == 0 and (alias_case / "out" / "foo.obj").is_file()
              and bool(alias_recs) and alias_recs[-1].get("route") == "gpu_direct_ir",
              (alias_proc.returncode, alias_proc.stderr, alias_recs))

        # --- 6. State summary / reset parity on deterministic JSONL. ---
        summary_state = base / "summary_state.jsonl"
        summary_records = [
            {"key": "k1", "tu": "a.cpp", "kind": "cpp", "obj": "a.obj", "route": "gpu_direct_ir",
             "status": "GPU_PASS", "reason": "pass", "cache_hit": False,
             "seconds": {"total": 1.25, "gpu": 1.2, "preprocess": 0.05, "front": 0.3,
                         "gpu2exe": 0.85, "cl": 0.0}},
            {"key": "k2", "tu": "b.cpp", "kind": "cpp", "obj": "b.obj", "route": "gpu_cpp",
             "status": "GPU_PASS", "reason": "pass", "cache_hit": False,
             "seconds": {"total": 2.0, "gpu": 2.0, "preprocess": 0.1, "front": 0.4,
                         "gpu2exe": 1.5, "cl": 0.0}},
            {"key": "k3", "tu": "c.c", "kind": "c", "obj": "c.obj", "route": "gpu_c",
             "status": "GPU_PASS", "reason": "pass", "cache_hit": False,
             "seconds": {"total": 0.5, "gpu": 0.5, "preprocess": 0.0, "front": 0.0,
                         "gpu2exe": 0.5, "cl": 0.0}},
            {"key": "k4", "tu": "d.cpp", "kind": "cpp", "obj": "d.obj", "route": "msvc_fallback",
             "status": "MSVC_FALLBACK", "reason": "front_parse_error", "cache_hit": False,
             "seconds": {"total": 3.0, "gpu": 0.4, "preprocess": 0.1, "front": 0.3,
                         "gpu2exe": 0.0, "cl": 2.6}},
            {"key": "k5", "tu": "e.cpp", "kind": "cpp", "obj": "e.obj", "route": "msvc_fallback",
             "status": "MSVC_FALLBACK", "reason": "gpu2exe_failed", "cache_hit": False,
             "seconds": {"total": 4.0, "gpu": 0.5, "preprocess": 0.1, "front": 0.4,
                         "gpu2exe": 0.0, "cl": 3.5}},
            {"key": "k6", "tu": "f.cpp", "kind": "cpp", "obj": "f.obj", "route": "cpu_o2",
             "status": "CPU_O2", "reason": "cpu_o2_list", "cache_hit": False,
             "seconds": {"total": 1.0, "cl": 1.0}},
            {"key": "k7", "tu": "g.cpp", "kind": "cpp", "obj": "g.obj", "route": "cpu_steal",
             "status": "CPU_STEAL", "reason": "work_steal", "cache_hit": False, "tu_bytes": 100,
             "seconds": {"total": 1.5, "gpu": 1.4, "preprocess": 0.1, "front": 0.1,
                         "gpu2exe": 0.0, "cl": 1.3}},
            {"key": "k8", "tu": "h.cpp", "kind": "cpp", "obj": "h.obj", "route": "failed",
             "status": "COMPILE_FAIL", "reason": "front_oom", "cache_hit": False,
             "seconds": {"total": 0.25, "gpu": 0.25, "preprocess": 0.05, "front": 0.2,
                         "gpu2exe": 0.0, "cl": 0.0}},
            {"key": "k1", "tu": "a.cpp", "kind": "cpp", "obj": "a.obj", "route": "cached_obj",
             "status": "CACHE_HIT", "reason": "object_cache", "cache_hit": True,
             "seconds": {"total": 0.02, "gpu": 0.0, "preprocess": 0.0, "front": 0.0,
                         "gpu2exe": 0.0, "cl": 0.0}},
        ]
        summary_state.write_text("".join(json.dumps(r, sort_keys=True) + "\n"
                                         for r in summary_records), encoding="utf-8")
        for extra in ([], ["--verbose"]):
            py_sum = subprocess.run([PY, str(PY_DRIVER), "--summary", "--state-file",
                                     str(summary_state)] + extra, capture_output=True, text=True,
                                    timeout=60, env=clean_env({"GPU2EXE_DRIVER": "python"}))
            nv_sum = subprocess.run([str(DRIVER), "--summary", "--state-file",
                                     str(summary_state)] + extra, capture_output=True, text=True,
                                    timeout=60, env=clean_env())
            check("summary %s rc" % (extra or ["plain"]),
                  py_sum.returncode == nv_sum.returncode == 0, nv_sum.stderr)
            check("summary %s stdout parity" % (extra or ["plain"]),
                  py_sum.stdout == nv_sum.stdout,
                  "python=%r native=%r" % (py_sum.stdout, nv_sum.stdout))
        reset_state = base / "reset_state.jsonl"
        reset_state.write_text('{"key": "x"}\n', encoding="utf-8")
        nv_reset = subprocess.run([str(DRIVER), "--reset-summary", "--state-file",
                                   str(reset_state)], capture_output=True, text=True, timeout=60,
                                  env=clean_env())
        check("reset-summary clears state",
              nv_reset.returncode == 0 and reset_state.read_text(encoding="utf-8") == "",
              nv_reset.stderr)

        # --- 5. Native timeout / job-object kill / output capture. ---
        slow_dir = base / "sleep_tool"
        slow_dir.mkdir()
        marker = slow_dir / "survived.txt"
        slow_tool = slow_dir / "slow_tool.py"
        slow_tool.write_text(
            "import pathlib, sys, time\n"
            "print('slow-out', flush=True)\n"
            "print('slow-err', file=sys.stderr, flush=True)\n"
            "time.sleep(6)\n"
            "pathlib.Path(%r).write_text('survived', encoding='utf-8')\n" % str(marker),
            encoding="utf-8")
        timeout_dir = base / "timeout_work"
        (timeout_dir / "src").mkdir(parents=True)
        (timeout_dir / "src" / "t.c").write_text("int t(void) { return 1; }\n", encoding="utf-8")
        timeout_state = timeout_dir / "state.jsonl"
        start = time.perf_counter()
        tproc = subprocess.run(
            [str(DRIVER), "--gpu2exe", str(slow_tool), "--cl", str(h.tools / "cl.py"),
             "--state-file", str(timeout_state), "--no-guard", "--no-obj-cache", "--strict",
             "--gpu-timeout", "0.4", "/c", "/Fo" + str(timeout_dir / "t.obj"), "src/t.c"],
            cwd=str(timeout_dir), env=h.env(), capture_output=True, text=True, errors="replace",
            timeout=30)
        elapsed = time.perf_counter() - start
        time.sleep(0.5)
        trecords = [json.loads(ln) for ln in timeout_state.read_text(encoding="utf-8").splitlines()
                    if ln.strip()] if timeout_state.is_file() else []
        check("timeout exits nonzero quickly",
              tproc.returncode != 0 and elapsed < 4.0,
              "rc=%s elapsed=%.2f stderr=%r" % (tproc.returncode, elapsed, tproc.stderr))
        check("timeout kills child tree (marker absent)", not marker.exists(), marker)
        check("timeout record reason gpu2exe_timeout",
              bool(trecords) and trecords[-1].get("reason") == "gpu2exe_timeout"
              and trecords[-1].get("route") == "failed", trecords)

        # --- 7. Persistent negative route cache (perf/simd-batch-failure 562a4a9). ---
        def route_cache_files(case_work):
            root = case_work / "gpu2exe_route_cache"
            if not root.is_dir():
                return []
            return sorted(p for p in root.iterdir() if p.is_file() and p.suffix == ".json")

        def route_cache_tmp_files(case_work):
            root = case_work / "gpu2exe_route_cache"
            if not root.is_dir():
                return []
            return sorted(p.name for p in root.iterdir()
                          if p.is_file() and p.name.endswith(".tmp"))

        def gpu_source_names(calls):
            names = []
            for call in calls:
                if call.get("tool") != "gpu2exe":
                    continue
                for arg in call.get("argv", []):
                    if pathlib.Path(arg).suffix.lower() in (".c", ".cpp", ".cc", ".cxx"):
                        names.append(pathlib.Path(arg).name.lower())
            return names

        def tool_count(calls, tool):
            return sum(1 for call in calls if call.get("tool") == tool)

        def read_json_file(path):
            return json.loads(path.read_text(encoding="utf-8"))

        def unlink_quiet(path):
            try:
                path.unlink()
            except OSError:
                pass

        def sorted_records(records):
            return sorted([normalize_record(r) for r in records],
                          key=lambda r: json.dumps(r, sort_keys=True))

        def sorted_calls(calls, work_dir=None):
            norm = normalize_calls(calls)
            if work_dir is not None:
                prefix = str(work_dir)
                for rec in norm:
                    if "argv" in rec:
                        rec["argv"] = [arg.replace(prefix, "<WORK>") for arg in rec["argv"]]
            return sorted(norm, key=lambda r: json.dumps(r, sort_keys=True))

        # 7a. Single-source cold/warm, cross-driver cache compatibility, entry parity.
        rs_case = base / "route_single"
        (rs_case / "src").mkdir(parents=True)
        rc_source_text = "int simd_fn(void) { return 1; }\n"
        (rs_case / "src" / "sim.c").write_text(rc_source_text, encoding="utf-8")
        rc_cfg = {"gpu2exe": {"simd_names": ["sim.c"]}}
        rc_args = ["/nologo", "/c", "/Foout\\sim.obj", "src/sim.c"]
        rs_work = rs_case / "work"
        rs_state = rs_case / "state.jsonl"

        nv_cold = h.compile("native", rs_case, rs_state, rc_args, config=rc_cfg,
                            work_dir=rs_work)
        nv_files = route_cache_files(rs_work)
        nv_entry = read_json_file(nv_files[0]) if len(nv_files) == 1 else {}
        check("route cache native cold single-source records SIMD fallback",
              nv_cold[0].returncode == 0 and (rs_case / "out" / "sim.obj").is_file()
              and tool_count(nv_cold[1], "gpu2exe") == 1
              and tool_count(nv_cold[1], "cl") == 1
              and len(nv_files) == 1 and not route_cache_tmp_files(rs_work)
              and len(nv_cold[2]) == 1
              and nv_cold[2][0].get("route") == "msvc_fallback"
              and nv_cold[2][0].get("reason") == "gpu2exe_unsupported_simd"
              and "route_cache_hit" not in nv_cold[2][0]
              and nv_entry.get("version") == 1
              and nv_entry.get("key") == nv_files[0].stem
              and nv_entry.get("reason") == "gpu2exe_unsupported_simd"
              and nv_entry.get("kind") == "c"
              and isinstance(nv_entry.get("flags"), list)
              and len(str(nv_entry.get("tool_fingerprint", ""))) == 64
              and len(str(nv_entry.get("source_sha256", ""))) == 64
              and isinstance(nv_entry.get("created_ns"), int),
              (nv_cold[0].returncode, nv_cold[0].stderr, nv_cold[1], nv_cold[2], nv_files))

        unlink_quiet(rs_state)
        shutil.rmtree(rs_case / "out", ignore_errors=True)
        py_warm = h.compile("python", rs_case, rs_state, rc_args, config=rc_cfg,
                            work_dir=rs_work)
        check("route cache python oracle warm reads native entry",
              py_warm[0].returncode == 0 and (rs_case / "out" / "sim.obj").is_file()
              and tool_count(py_warm[1], "gpu2exe") == 0
              and tool_count(py_warm[1], "cl") == 1
              and len(py_warm[2]) == 1
              and py_warm[2][0].get("route") == "msvc_fallback"
              and py_warm[2][0].get("reason") == "gpu2exe_unsupported_simd"
              and py_warm[2][0].get("route_cache_hit") is True,
              (py_warm[0].returncode, py_warm[0].stderr, py_warm[1], py_warm[2]))

        unlink_quiet(rs_state)
        shutil.rmtree(rs_case / "out", ignore_errors=True)
        nv_warm = h.compile("native", rs_case, rs_state, rc_args, config=rc_cfg,
                            work_dir=rs_work)
        check("route cache native warm skips GPU and still runs cl fallback",
              nv_warm[0].returncode == 0 and (rs_case / "out" / "sim.obj").is_file()
              and tool_count(nv_warm[1], "gpu2exe") == 0
              and tool_count(nv_warm[1], "cl") == 1
              and len(nv_warm[2]) == 1
              and nv_warm[2][0].get("route") == "msvc_fallback"
              and nv_warm[2][0].get("reason") == "gpu2exe_unsupported_simd"
              and nv_warm[2][0].get("route_cache_hit") is True,
              (nv_warm[0].returncode, nv_warm[0].stderr, nv_warm[1], nv_warm[2]))
        check("route cache warm record parity native vs python",
              sorted_records(nv_warm[2]) == sorted_records(py_warm[2])
              and sorted_calls(nv_warm[1]) == sorted_calls(py_warm[1]),
              (sorted_records(nv_warm[2]), sorted_records(py_warm[2]),
               sorted_calls(nv_warm[1]), sorted_calls(py_warm[1])))

        py_work = rs_case / "work_py"
        py_work.mkdir(parents=True, exist_ok=True)
        py_state = rs_case / "state_py.jsonl"
        shutil.rmtree(rs_case / "out", ignore_errors=True)
        py_cold = h.compile("python", rs_case, py_state, rc_args, config=rc_cfg,
                            work_dir=py_work)
        py_files = route_cache_files(py_work)
        py_entry = read_json_file(py_files[0]) if len(py_files) == 1 else {}
        nv_cmp = {k: v for k, v in nv_entry.items() if k != "created_ns"}
        py_cmp = {k: v for k, v in py_entry.items() if k != "created_ns"}
        check("route cache native entry matches python oracle fields",
              py_cold[0].returncode == 0 and tool_count(py_cold[1], "gpu2exe") == 1
              and tool_count(py_cold[1], "cl") == 1 and len(py_files) == 1
              and nv_cmp == py_cmp,
              (nv_cmp, py_cmp, py_cold[0].stderr))

        unlink_quiet(py_state)
        shutil.rmtree(rs_case / "out", ignore_errors=True)
        nv_from_py = h.compile("native", rs_case, py_state, rc_args, config=rc_cfg,
                               work_dir=py_work)
        check("route cache native warm reads python entry",
              nv_from_py[0].returncode == 0 and (rs_case / "out" / "sim.obj").is_file()
              and tool_count(nv_from_py[1], "gpu2exe") == 0
              and tool_count(nv_from_py[1], "cl") == 1
              and len(nv_from_py[2]) == 1
              and nv_from_py[2][0].get("route_cache_hit") is True
              and nv_from_py[2][0].get("route") == "msvc_fallback"
              and nv_from_py[2][0].get("reason") == "gpu2exe_unsupported_simd",
              (nv_from_py[0].returncode, nv_from_py[0].stderr, nv_from_py[1], nv_from_py[2]))

        # 7b. Key invalidation: flags, source content, INCLUDE, mode flags, tool hash.
        flag_args = rc_args[:-1] + ["/DSIMD=2", "src/sim.c"]
        nv_flag = h.compile("native", rs_case, rs_case / "state_flag.jsonl", flag_args,
                            config=rc_cfg, work_dir=rs_work)
        check("route cache flag change invalidates entry",
              nv_flag[0].returncode == 0 and tool_count(nv_flag[1], "gpu2exe") == 1
              and tool_count(nv_flag[1], "cl") == 1
              and len(route_cache_files(rs_work)) == 2
              and "route_cache_hit" not in nv_flag[2][0]
              and nv_flag[2][0].get("reason") == "gpu2exe_unsupported_simd",
              (nv_flag[0].returncode, nv_flag[0].stderr, nv_flag[1], nv_flag[2],
               len(route_cache_files(rs_work))))

        (rs_case / "src" / "sim.c").write_text("int simd_changed(void) { return 7; }\n",
                                              encoding="utf-8")
        nv_src = h.compile("native", rs_case, rs_case / "state_src.jsonl", rc_args,
                           config=rc_cfg, work_dir=rs_work)
        check("route cache source content change invalidates entry",
              nv_src[0].returncode == 0 and tool_count(nv_src[1], "gpu2exe") == 1
              and tool_count(nv_src[1], "cl") == 1
              and len(route_cache_files(rs_work)) == 3
              and "route_cache_hit" not in nv_src[2][0]
              and nv_src[2][0].get("reason") == "gpu2exe_unsupported_simd",
              (nv_src[0].returncode, nv_src[1], nv_src[2], len(route_cache_files(rs_work))))
        (rs_case / "src" / "sim.c").write_text(rc_source_text, encoding="utf-8")

        include_env = {"INCLUDE": str(rs_case / "fake_include")}
        nv_inc = h.compile("native", rs_case, rs_case / "state_inc.jsonl", rc_args,
                           config=rc_cfg, work_dir=rs_work, env_extra=include_env)
        nv_inc_warm = h.compile("native", rs_case, rs_case / "state_inc2.jsonl", rc_args,
                                config=rc_cfg, work_dir=rs_work, env_extra=include_env)
        check("route cache INCLUDE env participates in entry key",
              nv_inc[0].returncode == 0 and tool_count(nv_inc[1], "gpu2exe") == 1
              and "route_cache_hit" not in nv_inc[2][0]
              and len(route_cache_files(rs_work)) == 4
              and nv_inc_warm[0].returncode == 0
              and tool_count(nv_inc_warm[1], "gpu2exe") == 0
              and tool_count(nv_inc_warm[1], "cl") == 1
              and nv_inc_warm[2][0].get("route_cache_hit") is True,
              (nv_inc[0].returncode, nv_inc[1], nv_inc[2], nv_inc_warm[1], nv_inc_warm[2],
               len(route_cache_files(rs_work))))

        nv_mode = h.compile("native", rs_case, rs_case / "state_mode.jsonl", rc_args,
                            config=rc_cfg, driver_opts=["--direct-ir"], work_dir=rs_work)
        check("route cache mode flags participate in entry key",
              nv_mode[0].returncode == 0 and tool_count(nv_mode[1], "gpu2exe") == 1
              and tool_count(nv_mode[1], "cl") == 1
              and "route_cache_hit" not in nv_mode[2][0]
              and len(route_cache_files(rs_work)) == 5,
              (nv_mode[0].returncode, nv_mode[1], nv_mode[2], len(route_cache_files(rs_work))))

        gpu_tool = h.tools / "gpu2exe.py"
        gpu_tool_bytes = gpu_tool.read_bytes()
        try:
            gpu_tool.write_bytes(gpu_tool_bytes + b"\n# route cache fingerprint change\n")
            nv_tool = h.compile("native", rs_case, rs_case / "state_tool.jsonl", rc_args,
                                config=rc_cfg, work_dir=rs_work)
        finally:
            gpu_tool.write_bytes(gpu_tool_bytes)
        nv_tool_warm = h.compile("native", rs_case, rs_case / "state_tool2.jsonl", rc_args,
                                 config=rc_cfg, work_dir=rs_work)
        check("route cache tool binary hash participates in fingerprint",
              nv_tool[0].returncode == 0 and tool_count(nv_tool[1], "gpu2exe") == 1
              and "route_cache_hit" not in nv_tool[2][0]
              and len(route_cache_files(rs_work)) == 6
              and nv_tool_warm[0].returncode == 0
              and tool_count(nv_tool_warm[1], "gpu2exe") == 0
              and nv_tool_warm[2][0].get("route_cache_hit") is True
              and not route_cache_tmp_files(rs_work),
              (nv_tool[0].returncode, nv_tool[1], nv_tool[2], nv_tool_warm[1], nv_tool_warm[2],
               len(route_cache_files(rs_work))))

        # 7c. Multi-source batch cold/warm parity, crossing driver-written caches.
        rb_case = base / "route_batch"
        (rb_case / "src").mkdir(parents=True)
        for fname in ("bad_simd1.c", "good_a.c", "bad_simd2.c", "good_b.c"):
            (rb_case / "src" / fname).write_text(
                "int %s_fn(void) { return 1; }\n" % fname[:-2], encoding="utf-8")
        rb_cfg = {"gpu2exe": {"simd_names": ["bad_simd1.c", "bad_simd2.c"]}}
        rb_args = ["/nologo", "/c", "/Foout\\", "src/bad_simd1.c", "src/good_a.c",
                   "src/bad_simd2.c", "src/good_b.c"]
        rb_opts = ["--jobs", "2"]
        rb_work_py = rb_case / "work_py"
        rb_work_nv = rb_case / "work_nv"
        rb_work_py.mkdir(parents=True, exist_ok=True)
        rb_work_nv.mkdir(parents=True, exist_ok=True)

        def bad_gpu_attempts(calls):
            return [n for n in gpu_source_names(calls)
                    if n in ("bad_simd1.c", "bad_simd2.c")]

        py_cold_b = h.compile("python", rb_case, rb_case / "py_cold.jsonl", rb_args,
                              config=rb_cfg, driver_opts=rb_opts, work_dir=rb_work_py)
        py_cold_recs = {r["tu"]: r for r in py_cold_b[2]}
        check("route cache python cold batch records SIMD fallbacks",
              py_cold_b[0].returncode == 0
              and len(bad_gpu_attempts(py_cold_b[1])) >= 2
              and tool_count(py_cold_b[1], "cl") == 2
              and len(route_cache_files(rb_work_py)) == 2
              and py_cold_recs.get("src/bad_simd1.c", {}).get("route") == "msvc_fallback"
              and py_cold_recs.get("src/bad_simd1.c", {}).get("reason")
              == "gpu2exe_unsupported_simd"
              and "route_cache_hit" not in py_cold_recs.get("src/bad_simd1.c", {})
              and py_cold_recs.get("src/good_a.c", {}).get("route") == "gpu_c"
              and py_cold_recs.get("src/good_b.c", {}).get("route") == "gpu_c",
              (py_cold_b[0].returncode, py_cold_b[0].stderr, py_cold_b[1],
               py_cold_b[2], route_cache_files(rb_work_py)))

        unlink_quiet(rb_case / "py_cold.jsonl")
        shutil.rmtree(rb_case / "out", ignore_errors=True)
        nv_warm_b = h.compile("native", rb_case, rb_case / "nv_warm_shared.jsonl", rb_args,
                              config=rb_cfg, driver_opts=rb_opts, work_dir=rb_work_py)
        nv_warm_recs = {r["tu"]: r for r in nv_warm_b[2]}
        check("route cache native batch warm skips cached SIMD GPU attempts",
              nv_warm_b[0].returncode == 0
              and not bad_gpu_attempts(nv_warm_b[1])
              and tool_count(nv_warm_b[1], "gpu2exe") >= 1
              and tool_count(nv_warm_b[1], "cl") == 2
              and all((rb_case / "out" / (n + ".obj")).is_file()
                      for n in ("bad_simd1", "good_a", "bad_simd2", "good_b"))
              and nv_warm_recs.get("src/bad_simd1.c", {}).get("route") == "msvc_fallback"
              and nv_warm_recs.get("src/bad_simd1.c", {}).get("reason")
              == "gpu2exe_unsupported_simd"
              and nv_warm_recs.get("src/bad_simd1.c", {}).get("route_cache_hit") is True
              and nv_warm_recs.get("src/bad_simd2.c", {}).get("route_cache_hit") is True
              and nv_warm_recs.get("src/good_a.c", {}).get("route") == "gpu_c"
              and nv_warm_recs.get("src/good_b.c", {}).get("route") == "gpu_c"
              and len(route_cache_files(rb_work_py)) == 2,
              (nv_warm_b[0].returncode, nv_warm_b[0].stderr, nv_warm_b[1],
               nv_warm_b[2], route_cache_files(rb_work_py)))

        shutil.rmtree(rb_case / "out", ignore_errors=True)
        py_warm_b = h.compile("python", rb_case, rb_case / "py_warm_shared.jsonl", rb_args,
                              config=rb_cfg, driver_opts=rb_opts, work_dir=rb_work_py)
        check("route cache batch warm record parity native vs python",
              sorted_records(nv_warm_b[2]) == sorted_records(py_warm_b[2])
              and not bad_gpu_attempts(py_warm_b[1])
              and tool_count(py_warm_b[1], "cl") == 2,
              (sorted_records(nv_warm_b[2]), sorted_records(py_warm_b[2]),
               py_warm_b[1]))
        check("route cache batch python summary keeps fallback reasons",
              subprocess.run([PY, str(PY_DRIVER), "--summary", "--state-file",
                              str(rb_case / "py_warm_shared.jsonl")],
                             env=clean_env({"GPU2EXE_DRIVER": "python"}), capture_output=True,
                             text=True, errors="replace", timeout=60).stdout.find(
                                 "fallback reasons: gpu2exe_unsupported_simd=2") >= 0,
              "missing fallback reasons line")

        nv_cold_b = h.compile("native", rb_case, rb_case / "nv_cold.jsonl", rb_args,
                              config=rb_cfg, driver_opts=rb_opts, work_dir=rb_work_nv)
        nv_cold_recs = {r["tu"]: r for r in nv_cold_b[2]}
        check("route cache native cold batch records SIMD fallbacks",
              nv_cold_b[0].returncode == 0
              and len(bad_gpu_attempts(nv_cold_b[1])) >= 2
              and tool_count(nv_cold_b[1], "cl") == 2
              and len(route_cache_files(rb_work_nv)) == 2
              and nv_cold_recs.get("src/bad_simd1.c", {}).get("route") == "msvc_fallback"
              and nv_cold_recs.get("src/bad_simd1.c", {}).get("reason")
              == "gpu2exe_unsupported_simd"
              and "route_cache_hit" not in nv_cold_recs.get("src/bad_simd1.c", {})
              and nv_cold_recs.get("src/good_a.c", {}).get("route") == "gpu_c",
              (nv_cold_b[0].returncode, nv_cold_b[0].stderr, nv_cold_b[1],
               nv_cold_b[2], route_cache_files(rb_work_nv)))
        check("route cache batch cold parity native vs python",
              sorted_records(nv_cold_b[2]) == sorted_records(py_cold_b[2])
              and sorted_calls(nv_cold_b[1], rb_work_nv)
              == sorted_calls(py_cold_b[1], rb_work_py),
              (sorted_records(nv_cold_b[2]), sorted_records(py_cold_b[2]),
               sorted_calls(nv_cold_b[1], rb_work_nv),
               sorted_calls(py_cold_b[1], rb_work_py)))

        (rb_case / "src" / "bad_simd1.c").write_text(
            "int bad_simd1_changed(void) { return 7; }\n", encoding="utf-8")
        shutil.rmtree(rb_case / "out", ignore_errors=True)
        nv_inv_b = h.compile("native", rb_case, rb_case / "nv_inv.jsonl", rb_args,
                             config=rb_cfg, driver_opts=rb_opts, work_dir=rb_work_nv)
        nv_inv_recs = {r["tu"]: r for r in nv_inv_b[2]}
        check("route cache batch source change invalidates only that TU",
              nv_inv_b[0].returncode == 0
              and any("bad_simd1.c" in gpu_source_names([c]) for c in nv_inv_b[1]
                      if c.get("tool") == "gpu2exe")
              and not any("bad_simd2.c" in gpu_source_names([c]) for c in nv_inv_b[1]
                          if c.get("tool") == "gpu2exe")
              and "route_cache_hit" not in nv_inv_recs.get("src/bad_simd1.c", {})
              and nv_inv_recs.get("src/bad_simd2.c", {}).get("route_cache_hit") is True
              and len(route_cache_files(rb_work_nv)) >= 3,
              (nv_inv_b[0].returncode, nv_inv_b[1], nv_inv_b[2],
               route_cache_files(rb_work_nv)))

        # 7d. Header-only GPU error (no source path) learns after batch isolation.
        rh_case = base / "route_header_only"
        (rh_case / "src").mkdir(parents=True)
        for fname in ("bad_h1.c", "good_h.c", "bad_h2.c"):
            (rh_case / "src" / fname).write_text(
                "int %s_fn(void) { return 2; }\n" % fname[:-2], encoding="utf-8")
        rh_cfg = {"gpu2exe": {"simd_names": ["bad_h1.c", "bad_h2.c"],
                              "simd_header_only": True}}
        rh_args = ["/nologo", "/c", "/Foout\\", "src/bad_h1.c", "src/good_h.c",
                   "src/bad_h2.c"]
        rh_py_work = rh_case / "work_py"
        rh_nv_work = rh_case / "work_nv"
        rh_py_work.mkdir(parents=True, exist_ok=True)
        rh_nv_work.mkdir(parents=True, exist_ok=True)
        py_h_cold = h.compile("python", rh_case, rh_case / "py_h_cold.jsonl", rh_args,
                              config=rh_cfg, driver_opts=["--jobs", "2"], work_dir=rh_py_work)
        unlink_quiet(rh_case / "py_h_cold.jsonl")
        shutil.rmtree(rh_case / "out", ignore_errors=True)
        nv_h_cold = h.compile("native", rh_case, rh_case / "nv_h_cold.jsonl", rh_args,
                              config=rh_cfg, driver_opts=["--jobs", "2"], work_dir=rh_nv_work)
        check("route cache header-only batch cold parity native vs python",
              py_h_cold[0].returncode == nv_h_cold[0].returncode == 0
              and len(route_cache_files(rh_py_work)) == 2
              and len(route_cache_files(rh_nv_work)) == 2
              and sorted_records(nv_h_cold[2]) == sorted_records(py_h_cold[2])
              and sorted_calls(nv_h_cold[1], rh_nv_work)
              == sorted_calls(py_h_cold[1], rh_py_work),
              (sorted_records(nv_h_cold[2]), sorted_records(py_h_cold[2]),
               sorted_calls(nv_h_cold[1], rh_nv_work),
               sorted_calls(py_h_cold[1], rh_py_work)))
        shutil.rmtree(rh_case / "out", ignore_errors=True)
        nv_h_warm = h.compile("native", rh_case, rh_case / "nv_h_warm.jsonl", rh_args,
                              config=rh_cfg, driver_opts=["--jobs", "2"], work_dir=rh_nv_work)
        check("route cache header-only batch warm skips cached SIMD TUs",
              nv_h_warm[0].returncode == 0
              and not [n for n in gpu_source_names(nv_h_warm[1])
                       if n in ("bad_h1.c", "bad_h2.c")]
              and tool_count(nv_h_warm[1], "cl") == 2
              and len(nv_h_warm[2]) == 3,
              (nv_h_warm[0].returncode, nv_h_warm[0].stderr, nv_h_warm[1], nv_h_warm[2]))
        nv_h_warm_recs = {r["tu"]: r for r in nv_h_warm[2]}
        check("route cache header-only batch warm records hits for both SIMD TUs",
              nv_h_warm[0].returncode == 0
              and nv_h_warm_recs.get("src/bad_h1.c", {}).get("route_cache_hit") is True
              and nv_h_warm_recs.get("src/bad_h2.c", {}).get("route_cache_hit") is True
              and nv_h_warm_recs.get("src/good_h.c", {}).get("route") == "gpu_c",
              (nv_h_warm[0].returncode, nv_h_warm[0].stderr, nv_h_warm[1], nv_h_warm[2]))

        # 7e. C++ direct path cache hit skips preprocess/frontend/gpu2exe.
        rcpp_case = base / "route_cpp"
        (rcpp_case / "src").mkdir(parents=True)
        (rcpp_case / "src" / "thing.cpp").write_text("int thing_fn() { return 4; }\n",
                                                      encoding="utf-8")
        rcpp_cfg = {"gpu2exe": {"simd_names": ["tu.c"]}}
        rcpp_args = ["/nologo", "/c", "/Foout\\thing.obj", "/std:c++20", "src/thing.cpp"]
        rcpp_work_py = rcpp_case / "work_py"
        rcpp_work_nv = rcpp_case / "work_nv"
        rcpp_work_py.mkdir(parents=True, exist_ok=True)
        rcpp_work_nv.mkdir(parents=True, exist_ok=True)
        py_cpp_cold = h.compile("python", rcpp_case, rcpp_case / "py_cpp_cold.jsonl",
                                rcpp_args, config=rcpp_cfg, work_dir=rcpp_work_py)
        unlink_quiet(rcpp_case / "py_cpp_cold.jsonl")
        shutil.rmtree(rcpp_case / "out", ignore_errors=True)
        nv_cpp_cold = h.compile("native", rcpp_case, rcpp_case / "nv_cpp_cold.jsonl",
                                rcpp_args, config=rcpp_cfg, work_dir=rcpp_work_nv)
        check("route cache C++ cold path parity native vs python",
              py_cpp_cold[0].returncode == nv_cpp_cold[0].returncode == 0
              and len(route_cache_files(rcpp_work_py)) == 1
              and len(route_cache_files(rcpp_work_nv)) == 1
              and sorted_records(nv_cpp_cold[2]) == sorted_records(py_cpp_cold[2])
              and sorted_calls(nv_cpp_cold[1], rcpp_work_nv)
              == sorted_calls(py_cpp_cold[1], rcpp_work_py),
              (sorted_records(nv_cpp_cold[2]), sorted_records(py_cpp_cold[2]),
               sorted_calls(nv_cpp_cold[1], rcpp_work_nv),
               sorted_calls(py_cpp_cold[1], rcpp_work_py)))
        shutil.rmtree(rcpp_case / "out", ignore_errors=True)
        nv_cpp_warm = h.compile("native", rcpp_case, rcpp_case / "nv_cpp_warm.jsonl",
                                rcpp_args, config=rcpp_cfg, work_dir=rcpp_work_py)
        check("route cache C++ hit skips preprocess, frontend and gpu2exe",
              nv_cpp_warm[0].returncode == 0 and tool_count(nv_cpp_warm[1], "cl") == 1
              and tool_count(nv_cpp_warm[1], "front") == 0
              and tool_count(nv_cpp_warm[1], "gpu2exe") == 0
              and len(nv_cpp_warm[2]) == 1
              and nv_cpp_warm[2][0].get("route") == "msvc_fallback"
              and nv_cpp_warm[2][0].get("reason") == "gpu2exe_unsupported_simd"
              and nv_cpp_warm[2][0].get("route_cache_hit") is True,
              (nv_cpp_warm[0].returncode, nv_cpp_warm[0].stderr, nv_cpp_warm[1],
               nv_cpp_warm[2]))
        shutil.rmtree(rcpp_case / "out", ignore_errors=True)
        py_cpp_warm = h.compile("python", rcpp_case, rcpp_case / "py_cpp_warm.jsonl",
                                rcpp_args, config=rcpp_cfg, work_dir=rcpp_work_nv)
        check("route cache C++ warm parity cross driver",
              py_cpp_warm[0].returncode == 0 and tool_count(py_cpp_warm[1], "cl") == 1
              and tool_count(py_cpp_warm[1], "front") == 0
              and tool_count(py_cpp_warm[1], "gpu2exe") == 0
              and sorted_records(py_cpp_warm[2]) == sorted_records(nv_cpp_warm[2])
              and sorted_calls(py_cpp_warm[1], rcpp_work_nv)
              == sorted_calls(nv_cpp_warm[1], rcpp_work_py),
              (py_cpp_warm[0].returncode, py_cpp_warm[0].stderr, py_cpp_warm[1],
               py_cpp_warm[2], sorted_records(nv_cpp_warm[2]),
               sorted_calls(py_cpp_warm[1], rcpp_work_nv),
               sorted_calls(nv_cpp_warm[1], rcpp_work_py)))

        # 7f. Failed fallback is not cached; strict and GPU2EXE_ROUTE_CACHE=0 bypass.
        rg_case = base / "route_guards"
        (rg_case / "src").mkdir(parents=True)
        (rg_case / "src" / "guard.c").write_text("int guard_fn(void) { return 3; }\n",
                                                 encoding="utf-8")
        rg_work = rg_case / "work"
        rg_args = ["/nologo", "/c", "/Foout\\guard.obj", "src/guard.c"]
        rg_bad_cfg = {"gpu2exe": {"simd_names": ["guard.c"]}, "cl": {"mode": "fail_parse"}}
        rg_ok_cfg = {"gpu2exe": {"simd_names": ["guard.c"]}}
        rg_fail = h.compile("native", rg_case, rg_case / "g_fail.jsonl", rg_args,
                            config=rg_bad_cfg, work_dir=rg_work)
        check("route cache failed cl fallback is not recorded",
              rg_fail[0].returncode != 0 and len(route_cache_files(rg_work)) == 0
              and tool_count(rg_fail[1], "gpu2exe") == 1
              and tool_count(rg_fail[1], "cl") == 1,
              (rg_fail[0].returncode, rg_fail[0].stderr, rg_fail[1], rg_fail[2],
               route_cache_files(rg_work)))
        rg_ok = h.compile("native", rg_case, rg_case / "g_ok.jsonl", rg_args,
                          config=rg_ok_cfg, work_dir=rg_work)
        rg_strict = h.compile("native", rg_case, rg_case / "g_strict.jsonl", rg_args,
                              config=rg_ok_cfg, driver_opts=["--strict"], work_dir=rg_work)
        rg_disabled = h.compile("native", rg_case, rg_case / "g_disabled.jsonl", rg_args,
                                config=rg_ok_cfg, work_dir=rg_work,
                                env_extra={"GPU2EXE_ROUTE_CACHE": "0"})
        check("route cache guard behaviors (record, strict ignore, env disable)",
              rg_ok[0].returncode == 0 and len(route_cache_files(rg_work)) == 1
              and tool_count(rg_ok[1], "gpu2exe") == 1
              and "route_cache_hit" not in rg_ok[2][0]
              and rg_strict[0].returncode != 0 and tool_count(rg_strict[1], "gpu2exe") == 1
              and tool_count(rg_strict[1], "cl") == 0
              and rg_strict[2][0].get("route") == "failed"
              and rg_strict[2][0].get("reason") == "gpu2exe_unsupported_simd"
              and rg_disabled[0].returncode == 0
              and tool_count(rg_disabled[1], "gpu2exe") == 1
              and tool_count(rg_disabled[1], "cl") == 1
              and rg_disabled[2][0].get("route") == "msvc_fallback"
              and "route_cache_hit" not in rg_disabled[2][0],
              (rg_ok[0].returncode, rg_strict[0].returncode, rg_disabled[0].returncode,
               rg_ok[1], rg_strict[1], rg_disabled[1], rg_ok[2], rg_strict[2],
               rg_disabled[2], route_cache_files(rg_work)))
        rg_off_work = rg_case / "work_off"
        rg_off = h.compile("native", rg_case, rg_case / "g_off.jsonl", rg_args,
                           config=rg_ok_cfg, work_dir=rg_off_work,
                           env_extra={"GPU2EXE_ROUTE_CACHE": "0"})
        check("route cache GPU2EXE_ROUTE_CACHE=0 disables recording",
              rg_off[0].returncode == 0
              and not (rg_off_work / "gpu2exe_route_cache").exists()
              and tool_count(rg_off[1], "gpu2exe") == 1
              and tool_count(rg_off[1], "cl") == 1
              and "route_cache_hit" not in rg_off[2][0],
              (rg_off[0].returncode, rg_off[1], rg_off[2],
               list(rg_off_work.iterdir()) if rg_off_work.is_dir() else []))
        py_strict = h.compile("python", rg_case, rg_case / "py_strict.jsonl", rg_args,
                              config=rg_ok_cfg, driver_opts=["--strict"], work_dir=rg_work)
        py_disabled = h.compile("python", rg_case, rg_case / "py_disabled.jsonl", rg_args,
                                config=rg_ok_cfg, work_dir=rg_work,
                                env_extra={"GPU2EXE_ROUTE_CACHE": "0"})
        check("route cache strict/env-disable parity native vs python",
              sorted_records(py_strict[2]) == sorted_records(rg_strict[2])
              and sorted_calls(py_strict[1]) == sorted_calls(rg_strict[1])
              and sorted_records(py_disabled[2]) == sorted_records(rg_disabled[2])
              and sorted_calls(py_disabled[1]) == sorted_calls(rg_disabled[1]),
              (sorted_records(py_strict[2]), sorted_records(rg_strict[2]),
               sorted_records(py_disabled[2]), sorted_records(rg_disabled[2]),
               sorted_calls(py_strict[1]), sorted_calls(rg_strict[1]),
               sorted_calls(py_disabled[1]), sorted_calls(rg_disabled[1])))

        # 7g. GPU limit/VRAM/OOM failure logs and deterministic limit route cache.
        lc_case = base / "limit_route"
        (lc_case / "src").mkdir(parents=True)
        for name in ("nested.c", "vram.c", "oom.c"):
            (lc_case / "src" / name).write_text(
                "int %s_fn(void) { return 4; }\n" % name[:-2], encoding="utf-8")
        nested_tmpl = "gpu2exe: error: {tu}: in function 'f92': the code is nested too deeply"
        vram_tmpl = (
            "gpu2exe: error: {tu}: GPU VRAM budget exceeded while growing Preprocessed source "
            "(need 1.0 MiB, tracked 1.0 MiB, budget 1 MiB); compile fewer files per wave "
            "(lower --batch-size)"
        )
        oom_tmpl = "gpu2exe: error: {tu}: out of memory"
        lc_cfg = {"gpu2exe": {"fail_text_by_name": {
            "nested.c": nested_tmpl, "vram.c": vram_tmpl, "oom.c": oom_tmpl}}}

        def lc_expected(template, name):
            where = str(lc_case / "src" / name).replace("\\", "/")
            return template.replace("{tu}", where) + "\n"

        def lc_args(name):
            return ["/nologo", "/c", "/Foout\\" + name[:-2] + ".obj", "src/" + name]

        lc_work_py = lc_case / "work_py"
        lc_work_nv = lc_case / "work_nv"
        lc_work_py.mkdir()
        lc_work_nv.mkdir()
        py_lim_cold = h.compile("python", lc_case, lc_case / "py_lim_cold.jsonl",
                                lc_args("nested.c"), config=lc_cfg, work_dir=lc_work_py)
        py_lim_files = route_cache_files(lc_work_py)
        py_lim_entry = read_json_file(py_lim_files[0]) if len(py_lim_files) == 1 else {}
        nv_lim_cold = h.compile("native", lc_case, lc_case / "nv_lim_cold.jsonl",
                                lc_args("nested.c"), config=lc_cfg, work_dir=lc_work_nv)
        nv_lim_files = route_cache_files(lc_work_nv)
        nv_lim_entry = read_json_file(nv_lim_files[0]) if len(nv_lim_files) == 1 else {}
        check("limit route cache native cold records gpu2exe_limit log and cache",
              nv_lim_cold[0].returncode == 0
              and (lc_case / "out" / "nested.obj").is_file()
              and tool_count(nv_lim_cold[1], "gpu2exe") == 1
              and tool_count(nv_lim_cold[1], "cl") == 1
              and len(nv_lim_cold[2]) == 1
              and nv_lim_cold[2][0].get("route") == "msvc_fallback"
              and nv_lim_cold[2][0].get("reason") == "gpu2exe_limit"
              and nv_lim_cold[2][0].get("gpu_fail_log")
              == lc_expected(nested_tmpl, "nested.c")
              and "route_cache_hit" not in nv_lim_cold[2][0]
              and len(nv_lim_files) == 1 and not route_cache_tmp_files(lc_work_nv)
              and nv_lim_entry.get("reason") == "gpu2exe_limit"
              and isinstance(nv_lim_entry.get("created_ns"), int),
              (nv_lim_cold[0].returncode, nv_lim_cold[0].stderr, nv_lim_cold[1],
               nv_lim_cold[2], nv_lim_files, nv_lim_entry))
        py_cmp_entry = {k: v for k, v in py_lim_entry.items() if k != "created_ns"}
        nv_cmp_entry = {k: v for k, v in nv_lim_entry.items() if k != "created_ns"}
        check("limit route cache cold parity native vs python",
              py_lim_cold[0].returncode == nv_lim_cold[0].returncode == 0
              and bool(py_lim_entry) and py_cmp_entry == nv_cmp_entry
              and sorted_records(nv_lim_cold[2]) == sorted_records(py_lim_cold[2])
              and sorted_calls(nv_lim_cold[1], lc_work_nv)
              == sorted_calls(py_lim_cold[1], lc_work_py),
              (py_cmp_entry, nv_cmp_entry, sorted_records(nv_lim_cold[2]),
               sorted_records(py_lim_cold[2]),
               sorted_calls(nv_lim_cold[1], lc_work_nv),
               sorted_calls(py_lim_cold[1], lc_work_py), py_lim_cold[0].stderr,
               nv_lim_cold[0].stderr))

        unlink_quiet(lc_case / "nv_lim_cold.jsonl")
        shutil.rmtree(lc_case / "out", ignore_errors=True)
        nv_lim_warm = h.compile("native", lc_case, lc_case / "nv_lim_warm.jsonl",
                                lc_args("nested.c"), config=lc_cfg, work_dir=lc_work_py)
        check("limit route cache native warm reads python entry and skips GPU",
              nv_lim_warm[0].returncode == 0
              and (lc_case / "out" / "nested.obj").is_file()
              and tool_count(nv_lim_warm[1], "gpu2exe") == 0
              and tool_count(nv_lim_warm[1], "cl") == 1
              and len(nv_lim_warm[2]) == 1
              and nv_lim_warm[2][0].get("route") == "msvc_fallback"
              and nv_lim_warm[2][0].get("reason") == "gpu2exe_limit"
              and nv_lim_warm[2][0].get("route_cache_hit") is True
              and "gpu_fail_log" not in nv_lim_warm[2][0],
              (nv_lim_warm[0].returncode, nv_lim_warm[0].stderr, nv_lim_warm[1],
               nv_lim_warm[2]))
        unlink_quiet(lc_case / "py_lim_cold.jsonl")
        shutil.rmtree(lc_case / "out", ignore_errors=True)
        py_lim_warm = h.compile("python", lc_case, lc_case / "py_lim_warm.jsonl",
                                lc_args("nested.c"), config=lc_cfg, work_dir=lc_work_nv)
        check("limit route cache warm parity across drivers",
              py_lim_warm[0].returncode == 0
              and tool_count(py_lim_warm[1], "gpu2exe") == 0
              and tool_count(py_lim_warm[1], "cl") == 1
              and sorted_records(py_lim_warm[2]) == sorted_records(nv_lim_warm[2])
              and sorted_calls(py_lim_warm[1], lc_work_nv)
              == sorted_calls(nv_lim_warm[1], lc_work_py),
              (py_lim_warm[0].stderr, sorted_records(py_lim_warm[2]),
               sorted_records(nv_lim_warm[2]),
               sorted_calls(py_lim_warm[1], lc_work_nv),
               sorted_calls(nv_lim_warm[1], lc_work_py)))

        for case_name, tmpl, expect_reason in (
            ("vram", vram_tmpl, "gpu2exe_vram_budget"),
            ("oom", oom_tmpl, "gpu2exe_oom"),
        ):
            fname = case_name + ".c"
            py_proc = h.compile("python", lc_case, lc_case / ("py_" + case_name + ".jsonl"),
                                lc_args(fname), config=lc_cfg, work_dir=lc_work_py)
            nv_proc = h.compile("native", lc_case, lc_case / ("nv_" + case_name + ".jsonl"),
                                lc_args(fname), config=lc_cfg, work_dir=lc_work_nv)
            check("%s fallback classification/log parity native vs python" % case_name,
                  py_proc[0].returncode == nv_proc[0].returncode == 0
                  and (lc_case / "out" / (case_name + ".obj")).is_file()
                  and tool_count(py_proc[1], "gpu2exe") == 1
                  and tool_count(nv_proc[1], "gpu2exe") == 1
                  and tool_count(py_proc[1], "cl") == 1
                  and tool_count(nv_proc[1], "cl") == 1
                  and len(py_proc[2]) == 1 and len(nv_proc[2]) == 1
                  and py_proc[2][0].get("route") == "msvc_fallback"
                  and py_proc[2][0].get("reason") == expect_reason
                  and py_proc[2][0].get("gpu_fail_log") == lc_expected(tmpl, fname)
                  and sorted_records(nv_proc[2]) == sorted_records(py_proc[2])
                  and sorted_calls(nv_proc[1], lc_work_nv)
                  == sorted_calls(py_proc[1], lc_work_py)
                  and len(route_cache_files(lc_work_py)) == 1
                  and len(route_cache_files(lc_work_nv)) == 1,
                  (py_proc[0].returncode, nv_proc[0].returncode, py_proc[0].stderr,
                   nv_proc[0].stderr, py_proc[2], nv_proc[2],
                   route_cache_files(lc_work_py), route_cache_files(lc_work_nv)))

        # 7h. Warm object/preprocess cache hits skip NegativeRouteCache construction.
        def sidecar_tool_names(case_work):
            sidecar = case_work / "gpu2exe_obj_cache" / ".tool_hash_cache.json"
            if not sidecar.is_file():
                return []
            data = read_json_file(sidecar)
            if not isinstance(data, dict):
                return []
            return sorted(pathlib.Path(str(key)).name.lower() for key in data)

        obj_tool_names = sorted(pathlib.Path(str(h.tools / name)).name.lower()
                                for name in ("front.py", "front_gpu.py", "gpu2exe.py", "cl.py"))

        def make_warm_route_case(name):
            case = base / ("warm_route_" + name)
            (case / "src").mkdir(parents=True)
            (case / "src" / "wa.cpp").write_text("int wa() { return 1; }\n", encoding="utf-8")
            (case / "src" / "wb.cpp").write_text("int wb() { return 2; }\n", encoding="utf-8")
            work = case / "work"
            work.mkdir()
            return case, work

        # Single-TU object-cache hit created by the Python oracle (no native sidecar yet).
        wo_case, wo_work = make_warm_route_case("obj_single")
        wo_args = ["/nologo", "/c", "/Foout\\wa.obj", "/std:c++20", "src/wa.cpp"]
        wo_opts = ["--direct-ir"]
        py_cold_wo = h.compile("python", wo_case, wo_case / "py_cold.jsonl", wo_args,
                               driver_opts=wo_opts, work_dir=wo_work, use_cache=True)
        unlink_quiet(wo_case / "py_cold.jsonl")
        shutil.rmtree(wo_case / "out", ignore_errors=True)
        py_warm_wo = h.compile("python", wo_case, wo_case / "py_warm.jsonl", wo_args,
                               driver_opts=wo_opts, work_dir=wo_work, use_cache=True)
        unlink_quiet(wo_case / "py_warm.jsonl")
        shutil.rmtree(wo_case / "out", ignore_errors=True)
        nv_warm_wo = h.compile("native", wo_case, wo_case / "nv_warm.jsonl", wo_args,
                               driver_opts=wo_opts, work_dir=wo_work, use_cache=True)
        wo_sidecar = sidecar_tool_names(wo_work)
        check("warm obj cache single hit skips route cache construction",
              py_cold_wo[0].returncode == 0 and py_warm_wo[0].returncode == 0
              and nv_warm_wo[0].returncode == 0 and not nv_warm_wo[1]
              and bool(nv_warm_wo[2])
              and nv_warm_wo[2][0].get("route") == "cached_obj"
              and nv_warm_wo[2][0].get("cache_hit") is True
              and all(name in wo_sidecar for name in obj_tool_names)
              and route_cache_files(wo_work) == []
              and sorted_records(nv_warm_wo[2]) == sorted_records(py_warm_wo[2])
              and sorted_calls(nv_warm_wo[1]) == sorted_calls(py_warm_wo[1]),
              (nv_warm_wo[0].returncode, nv_warm_wo[0].stderr, wo_sidecar,
               obj_tool_names, route_cache_files(wo_work)))

        # Parallel all-warm object-cache hit.
        wo2_case, wo2_work = make_warm_route_case("obj_parallel")
        wo2_args = ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/wa.cpp", "src/wb.cpp"]
        wo2_opts = ["--jobs", "2", "--direct-ir"]
        py_cold_wo2 = h.compile("python", wo2_case, wo2_case / "py_cold.jsonl", wo2_args,
                                driver_opts=wo2_opts, work_dir=wo2_work, use_cache=True)
        unlink_quiet(wo2_case / "py_cold.jsonl")
        shutil.rmtree(wo2_case / "out", ignore_errors=True)
        py_warm_wo2 = h.compile("python", wo2_case, wo2_case / "py_warm.jsonl", wo2_args,
                                driver_opts=wo2_opts, work_dir=wo2_work, use_cache=True)
        unlink_quiet(wo2_case / "py_warm.jsonl")
        shutil.rmtree(wo2_case / "out", ignore_errors=True)
        nv_warm_wo2 = h.compile("native", wo2_case, wo2_case / "nv_warm.jsonl", wo2_args,
                                driver_opts=wo2_opts, work_dir=wo2_work, use_cache=True)
        wo2_sidecar = sidecar_tool_names(wo2_work)
        wo2_recs = nv_warm_wo2[2]
        check("warm obj cache parallel hit skips route cache construction",
              py_cold_wo2[0].returncode == 0 and py_warm_wo2[0].returncode == 0
              and nv_warm_wo2[0].returncode == 0 and not nv_warm_wo2[1]
              and len(wo2_recs) == 2
              and all(rec.get("route") == "cached_obj" and rec.get("cache_hit") is True
                      for rec in wo2_recs)
              and all(name in wo2_sidecar for name in obj_tool_names)
              and route_cache_files(wo2_work) == []
              and sorted_records(nv_warm_wo2[2]) == sorted_records(py_warm_wo2[2])
              and sorted_calls(nv_warm_wo2[1]) == sorted_calls(py_warm_wo2[1]),
              (nv_warm_wo2[0].returncode, nv_warm_wo2[0].stderr, wo2_sidecar,
               route_cache_files(wo2_work), sorted_records(nv_warm_wo2[2]),
               sorted_records(py_warm_wo2[2])))

        # Single-TU preprocess-manifest hit: cold run with route cache disabled keeps
        # front_gpu out of the shared sidecar; a warm hit must not add it.
        pp_warm_case, pp_warm_work, _, _, pp_warm_cfg, pp_warm_args, pp_warm_opts = \
            make_pp_case("warm_route_single")
        pp_warm_cold = compile_pp(pp_warm_case, pp_warm_work, "route_cold.jsonl",
                                  pp_warm_args, pp_warm_cfg, pp_warm_opts,
                                  env_extra={"GPU2EXE_ROUTE_CACHE": "0"})
        pp_warm_manifests = pp_manifest_files(pp_warm_work)
        for entry in (pp_warm_work / "gpu2exe_obj_cache").iterdir() \
                if (pp_warm_work / "gpu2exe_obj_cache").is_dir() else []:
            if entry.is_dir():
                try:
                    (entry / "manifest.json").unlink()
                except OSError:
                    pass
        pp_warm = compile_pp(pp_warm_case, pp_warm_work, "route_warm.jsonl",
                             pp_warm_args, pp_warm_cfg, pp_warm_opts)
        pp_warm_sidecar = sidecar_tool_names(pp_warm_work)
        check("warm pp cache single hit skips route cache construction",
              pp_warm_cold[0].returncode == 0 and pp_warm[0].returncode == 0
              and not pp_warm[1] and bool(pp_warm[2])
              and pp_warm[2][-1].get("route") == "cached_obj"
              and pp_warm[2][-1].get("cache_hit") is True
              and len(pp_warm_manifests) == 1
              and all(name in pp_warm_sidecar for name in obj_tool_names)
              and route_cache_files(pp_warm_work) == [],
              (pp_warm[0].returncode, pp_warm[0].stderr, pp_warm[1], pp_warm[2],
               pp_warm_manifests, pp_warm_sidecar, route_cache_files(pp_warm_work)))

        # Parallel all-warm preprocess-manifest hit (also exercises early return).
        pp2_case = base / "pp_warm_route_parallel"
        (pp2_case / "src").mkdir(parents=True)
        (pp2_case / "src" / "p1.cpp").write_text("int p1() { return 1; }\n", encoding="utf-8")
        (pp2_case / "src" / "p2.cpp").write_text("int p2() { return 2; }\n", encoding="utf-8")
        pp2_hdr = pp2_case / "pp_shared.hpp"
        pp2_hdr.write_text("int pp_shared = 1;\n", encoding="utf-8")
        pp2_cfg = {"cl": {"preprocess_text": '#line 1 "%s"\nint pp_shared;\n' % pp2_hdr}}
        pp2_work = pp2_case / "work"
        pp2_work.mkdir()
        pp2_args = ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/p1.cpp", "src/p2.cpp"]
        pp2_opts = ["--jobs", "2", "--direct-ir"]
        pp2_cold = h.compile("native", pp2_case, pp2_case / "cold.jsonl", pp2_args,
                             config=pp2_cfg, driver_opts=pp2_opts, work_dir=pp2_work,
                             use_cache=True, env_extra={"GPU2EXE_ROUTE_CACHE": "0"})
        pp2_manifests = pp_manifest_files(pp2_work)
        pp2_warm = h.compile("native", pp2_case, pp2_case / "warm.jsonl", pp2_args,
                             config=pp2_cfg, driver_opts=pp2_opts, work_dir=pp2_work,
                             use_cache=True)
        pp2_sidecar = sidecar_tool_names(pp2_work)
        pp2_recs = pp2_warm[2]
        check("warm pp cache parallel hit skips route cache construction and setup",
              pp2_cold[0].returncode == 0 and pp2_warm[0].returncode == 0
              and not pp2_warm[1] and len(pp2_recs) == 2
              and all(rec.get("route") == "cached_obj" and rec.get("cache_hit") is True
                      for rec in pp2_recs)
              and len(pp2_manifests) == 2
              and all(name in pp2_sidecar for name in obj_tool_names)
              and route_cache_files(pp2_work) == [],
              (pp2_warm[0].returncode, pp2_warm[0].stderr, pp2_warm[1], pp2_recs,
               pp2_manifests, pp2_sidecar, route_cache_files(pp2_work)))

        # Route-cache miss with the object cache enabled records front_gpu in the
        # shared tool hash sidecar (route fingerprint inputs unchanged).
        rs_share_case = base / "warm_route_sidecar_miss"
        (rs_share_case / "src").mkdir(parents=True)
        (rs_share_case / "src" / "bad.c").write_text(
            "int bad_fn(void) { return 1; }\n", encoding="utf-8")
        rs_share_work = rs_share_case / "work"
        rs_share_work.mkdir()
        rs_share_cfg = {"gpu2exe": {"simd_names": ["bad.c"]}}
        rs_share_args = ["/nologo", "/c", "/Foout\\bad.obj", "src/bad.c"]
        rs_share_cold = h.compile("native", rs_share_case, rs_share_case / "cold.jsonl",
                                  rs_share_args, config=rs_share_cfg,
                                  work_dir=rs_share_work, use_cache=True)
        rs_share_sidecar = sidecar_tool_names(rs_share_work)
        rs_share_files = route_cache_files(rs_share_work)
        rs_share_entry = read_json_file(rs_share_files[0]) \
            if len(rs_share_files) == 1 else {}
        check("route cache miss shares tool hash sidecar",
              rs_share_cold[0].returncode == 0 and len(rs_share_files) == 1
              and rs_share_entry.get("reason") == "gpu2exe_unsupported_simd"
              and len(str(rs_share_entry.get("tool_fingerprint", ""))) == 64
              and all(name in rs_share_sidecar for name in obj_tool_names),
              (rs_share_cold[0].returncode, rs_share_cold[0].stderr, rs_share_sidecar,
               rs_share_files, rs_share_entry))

        # --- 8. Memory admission, GPU reservation, OOM backoff and emit cap. ---
        def profile_events(text):
            out = []
            marker = "gpu2exe-driver-profile: "
            for line in text.splitlines():
                pos = line.find(marker)
                if pos < 0:
                    continue
                parts = line[pos + len(marker):].strip().split()
                if parts and parts[0].startswith("t="):
                    parts = parts[1:]
                if not parts:
                    continue
                event = parts[0]
                kv = {}
                for token in parts[1:]:
                    if "=" in token:
                        key, value = token.split("=", 1)
                        kv[key] = value
                out.append((event, kv))
            return out

        # 8a. Budget override caps and serializes native memory slots.
        mb_case = base / "mem_budget_slots"
        (mb_case / "src").mkdir(parents=True)
        for name in ("m1.cpp", "m2.cpp"):
            (mb_case / "src" / name).write_text(
                "int %s() { return 1; }\n" % name[:-4], encoding="utf-8")
        mb_work = mb_case / "work"
        mb_proc, mb_calls, mb_recs = h.compile(
            "native", mb_case, mb_case / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/m1.cpp", "src/m2.cpp"],
            config={"cl": {"delay_ms": 150}}, driver_opts=["--jobs", "2"], work_dir=mb_work,
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "400", "GPU2EXE_DRIVER_PROFILE": "1"})
        mb_events = profile_events(mb_proc.stderr)
        mb_budget = [kv for ev, kv in mb_events if ev == "mem_budget"]
        mb_acq = [kv for ev, kv in mb_events
                  if ev == "mem_slot" and kv.get("event") == "acquire"]
        mb_rel = [kv for ev, kv in mb_events
                  if ev == "mem_slot" and kv.get("event") == "release"]
        mb_stats = [kv for ev, kv in mb_events if ev == "mem_stats"]
        check("native memory budget override caps and serializes slots",
              mb_proc.returncode == 0 and (mb_case / "out" / "m1.obj").is_file()
              and (mb_case / "out" / "m2.obj").is_file()
              and len(mb_recs) == 2
              and len(mb_budget) == 1
              and mb_budget[0].get("override_mb") == "400"
              and mb_budget[0].get("budget_mb") == "400"
              and mb_budget[0].get("fraction") == "0.70"
              and mb_budget[0].get("cushion_mb") == "512"
              and len(mb_acq) >= 2 and len(mb_rel) >= 2
              and all(float(kv["reserved"]) <= float(kv["limit"]) for kv in mb_acq)
              and any(float(kv.get("wait_s", "0")) > 0.05 for kv in mb_acq)
              and mb_stats and int(mb_stats[0].get("waits", "0")) >= 1
              and int(mb_stats[0].get("peak_reserved_mb", "9999")) <= 400,
              (mb_proc.returncode, mb_proc.stderr, mb_budget, mb_acq, mb_rel, mb_stats))

        # 8b. Native batch and --from-ir gpu2exe calls reserve 512 MB.
        gb_case = base / "mem_gpu_reserve_batch"
        (gb_case / "src").mkdir(parents=True)
        for name in ("c1.c", "c2.c"):
            (gb_case / "src" / name).write_text(
                "int %s(void) { return 2; }\n" % name[:-2], encoding="utf-8")
        gb_proc, gb_calls, gb_recs = h.compile(
            "native", gb_case, gb_case / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "src/c1.c", "src/c2.c"],
            driver_opts=["--jobs", "2"], work_dir=gb_case / "work",
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048", "GPU2EXE_DRIVER_PROFILE": "1"})
        gb_512 = [kv for ev, kv in profile_events(gb_proc.stderr)
                  if ev == "mem_slot" and kv.get("event") == "acquire"
                  and kv.get("mb") == "512"]
        gi_case = base / "mem_gpu_reserve_ir"
        (gi_case / "src").mkdir(parents=True)
        for name in ("i1.cpp", "i2.cpp"):
            (gi_case / "src" / name).write_text(
                "int %s() { return 3; }\n" % name[:-4], encoding="utf-8")
        gi_proc, gi_calls, gi_recs = h.compile(
            "native", gi_case, gi_case / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/i1.cpp", "src/i2.cpp"],
            driver_opts=["--jobs", "2", "--direct-ir"], work_dir=gi_case / "work",
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048", "GPU2EXE_DRIVER_PROFILE": "1"})
        gi_512 = [kv for ev, kv in profile_events(gi_proc.stderr)
                  if ev == "mem_slot" and kv.get("event") == "acquire"
                  and kv.get("mb") == "512"]
        check("native memory admission reserves 512 MB for batch and from-IR gpu2exe",
              gb_proc.returncode == 0 and gi_proc.returncode == 0
              and all((gb_case / "out" / n).is_file() for n in ("c1.obj", "c2.obj"))
              and all((gi_case / "out" / n).is_file() for n in ("i1.obj", "i2.obj"))
              and len(gb_512) >= 1 and len(gi_512) >= 1,
              (gb_proc.returncode, gi_proc.returncode, gb_proc.stderr, gi_proc.stderr,
               gb_512, gi_512))

        # 8c. Native PCH OOM/crash retry pauses and still succeeds.
        def native_pch_retry_case(name, fail_key, expect_reason):
            case_dir = base / name
            (case_dir / "src").mkdir(parents=True)
            files, cl_args, config = pch_cluster_assets(["alpha"])
            for fname, text in files.items():
                (case_dir / "src" / fname).write_text(text, encoding="utf-8")
            config["front"][fail_key] = True
            proc, calls, recs = h.compile(
                "native", case_dir, case_dir / "state.jsonl", list(cl_args),
                config=config,
                driver_opts=["--pch", "--jobs", "2", "--direct-ir"],
                work_dir=case_dir / "work",
                env_extra={"GPU2EXE_MEM_BUDGET_MB": "4096",
                           "GPU2EXE_DRIVER_PROFILE": "1"})
            backoffs = [kv for ev, kv in profile_events(proc.stderr)
                        if ev == "mem_backoff" and kv.get("context") == "pch_retry"]
            return case_dir, files, proc, recs, backoffs, expect_reason

        po_dir, po_files, po_proc, po_recs, po_back, po_reason = native_pch_retry_case(
            "mem_pch_retry_oom", "fail_use_pch_oom", "front_oom")
        pc_dir, pc_files, pc_proc, pc_recs, pc_back, pc_reason = native_pch_retry_case(
            "mem_pch_retry_crash", "fail_use_pch_crash", "front_crash")
        check("native memory OOM backoff pauses PCH retry for front_oom and front_crash",
              po_proc.returncode == 0 and pc_proc.returncode == 0
              and len(po_recs) == 2 and len(pc_recs) == 2
              and all(rec.get("pch_fallback") == "front_oom"
                      and rec.get("route") == "gpu_direct_ir" and not rec.get("pch_used")
                      for rec in po_recs)
              and all(rec.get("pch_fallback") == "front_crash"
                      and rec.get("route") == "gpu_direct_ir" and not rec.get("pch_used")
                      for rec in pc_recs)
              and len(po_back) >= 2 and len(pc_back) >= 2
              and all((po_dir / "out" / (pathlib.Path(n).stem + ".obj")).is_file()
                      for n in po_files)
              and all((pc_dir / "out" / (pathlib.Path(n).stem + ".obj")).is_file()
                      for n in pc_files),
              (po_proc.returncode, po_proc.stderr, po_recs, po_back,
               pc_proc.returncode, pc_proc.stderr, pc_recs, pc_back))

        # 8d. Native gpu2exe_oom and front_oom fallbacks pause before cl fallback.
        go_case = base / "mem_oom_gpu_fallback"
        (go_case / "src").mkdir(parents=True)
        (go_case / "src" / "good.c").write_text("int good_fn(void) { return 1; }\n",
                                                encoding="utf-8")
        (go_case / "src" / "bad.c").write_text("int bad_fn(void) { return 2; }\n",
                                               encoding="utf-8")
        go_proc, go_calls, go_recs = h.compile(
            "native", go_case, go_case / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "src/good.c", "src/bad.c"],
            config={"gpu2exe": {"oom_names": ["bad.c"]}}, driver_opts=["--jobs", "2"],
            work_dir=go_case / "work",
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048", "GPU2EXE_DRIVER_PROFILE": "1"})
        go_back = [kv for ev, kv in profile_events(go_proc.stderr)
                   if ev == "mem_backoff" and kv.get("context") == "cl_fallback"]
        go_by_tu = {rec.get("tu"): rec for rec in go_recs}
        fo_case = base / "mem_oom_front_fallback"
        (fo_case / "src").mkdir(parents=True)
        for name in ("f1.cpp", "f2.cpp"):
            (fo_case / "src" / name).write_text(
                "int %s() { return 4; }\n" % name[:-4], encoding="utf-8")
        fo_proc, fo_calls, fo_recs = h.compile(
            "native", fo_case, fo_case / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "/std:c++20", "src/f1.cpp", "src/f2.cpp"],
            config={"front": {"mode": "oom"}}, driver_opts=["--jobs", "2"],
            work_dir=fo_case / "work",
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "2048", "GPU2EXE_DRIVER_PROFILE": "1"})
        fo_back = [kv for ev, kv in profile_events(fo_proc.stderr)
                   if ev == "mem_backoff" and kv.get("context") == "cl_fallback"]
        check("native memory OOM backoff pauses cl fallback for gpu2exe_oom and front_oom",
              go_proc.returncode == 0 and fo_proc.returncode == 0
              and (go_case / "out" / "good.obj").is_file()
              and (go_case / "out" / "bad.obj").is_file()
              and all((fo_case / "out" / (n + ".obj")).is_file() for n in ("f1", "f2"))
              and go_by_tu.get("src/good.c", {}).get("route") == "gpu_c"
              and go_by_tu.get("src/bad.c", {}).get("route") == "msvc_fallback"
              and go_by_tu.get("src/bad.c", {}).get("reason") == "gpu2exe_oom"
              and len(go_back) == 1
              and len(fo_recs) == 2
              and all(rec.get("route") == "msvc_fallback"
                      and rec.get("reason") == "front_oom" for rec in fo_recs)
              and len(fo_back) == 2,
              (go_proc.returncode, go_proc.stderr, go_recs, go_back,
               fo_proc.returncode, fo_proc.stderr, fo_recs, fo_back))

        # 8e. Native PCH emit worker cap drops under low headroom.
        ec_case = base / "mem_emit_cap_headroom"
        (ec_case / "src").mkdir(parents=True)
        ec_files, ec_args, ec_cfg = pch_cluster_assets(["alpha", "bravo", "charl"])
        for fname, text in ec_files.items():
            (ec_case / "src" / fname).write_text(text, encoding="utf-8")
        ec_proc, ec_calls, ec_recs = h.compile(
            "native", ec_case, ec_case / "state.jsonl", list(ec_args), config=ec_cfg,
            driver_opts=["--pch", "--jobs", "4", "--direct-ir"], work_dir=ec_case / "work",
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "4096", "GPU2EXE_DRIVER_PROFILE": "1"})
        ec_emit = [kv for ev, kv in profile_events(ec_proc.stderr)
                   if ev == "pch_emit_start"]
        el_case = base / "mem_emit_cap_low"
        (el_case / "src").mkdir(parents=True)
        el_files, el_args, el_cfg = pch_cluster_assets(["alpha", "bravo"])
        for fname, text in el_files.items():
            (el_case / "src" / fname).write_text(text, encoding="utf-8")
        el_proc, el_calls, el_recs = h.compile(
            "native", el_case, el_case / "state.jsonl", list(el_args), config=el_cfg,
            driver_opts=["--pch", "--jobs", "4", "--direct-ir"], work_dir=el_case / "work",
            env_extra={"GPU2EXE_MEM_BUDGET_MB": "1536", "GPU2EXE_DRIVER_PROFILE": "1"})
        el_emit = [kv for ev, kv in profile_events(el_proc.stderr)
                   if ev == "pch_emit_start"]
        check("native memory admission lowers PCH emit workers under low headroom",
              ec_proc.returncode == 0 and el_proc.returncode == 0
              and len(ec_recs) == 6 and all(rec.get("pch_used") for rec in ec_recs)
              and ec_emit and ec_emit[0].get("workers") == "2"
              and len(el_recs) == 4 and all(rec.get("pch_used") for rec in el_recs)
              and el_emit and el_emit[0].get("workers") == "1"
              and all((ec_case / "out" / (pathlib.Path(n).stem + ".obj")).is_file()
                      for n in ec_files)
              and all((el_case / "out" / (pathlib.Path(n).stem + ".obj")).is_file()
                      for n in el_files),
              (ec_proc.returncode, el_proc.returncode, ec_proc.stderr, el_proc.stderr,
               ec_emit, el_emit, ec_recs, el_recs))

        # 8f. Native default budget is 70 percent minus 512 MB cushion.
        db_case = base / "mem_dynamic_budget"
        (db_case / "src").mkdir(parents=True)
        for name in ("b1.c", "b2.c"):
            (db_case / "src" / name).write_text(
                "int %s(void) { return 5; }\n" % name[:-2], encoding="utf-8")
        db_proc, db_calls, db_recs = h.compile(
            "native", db_case, db_case / "state.jsonl",
            ["/nologo", "/c", "/Foout\\", "src/b1.c", "src/b2.c"],
            driver_opts=["--jobs", "2"], work_dir=db_case / "work",
            env_extra={"GPU2EXE_DRIVER_PROFILE": "1"})
        db_budget = [kv for ev, kv in profile_events(db_proc.stderr) if ev == "mem_budget"]
        db_expected = None
        if db_budget and db_budget[0].get("avail_mb", "-1") not in ("none", "-1"):
            db_expected = max(512, int(int(db_budget[0]["avail_mb"]) * 0.70) - 512)
        check("native memory default budget matches 70 percent minus 512 MB cushion",
              db_proc.returncode == 0
              and all((db_case / "out" / n).is_file() for n in ("b1.obj", "b2.obj"))
              and len(db_budget) == 1
              and db_budget[0].get("override_mb") == "-1"
              and db_budget[0].get("fraction") == "0.70"
              and db_budget[0].get("cushion_mb") == "512"
              and db_expected is not None
              and int(db_budget[0].get("budget_mb", "-1")) == db_expected,
              (db_proc.returncode, db_proc.stderr, db_budget, db_expected))

        # --- 9. Batch manifest multi-TU batching. ---
        def write_batch_manifest(case_dir, entries, name="batch.json"):
            path = case_dir / name
            path.write_text(json.dumps(entries), encoding="utf-8")
            return path

        def nested_obj_rel(*parts):
            return "\\".join(parts)

        bm_files = {
            "a.cpp": "int bm_a() { return 1; }\n",
            "b.cpp": "int bm_b() { return 2; }\n",
            "c.cpp": "int bm_c() { return 3; }\n",
        }
        bm_dir = make_parallel_case("batch_manifest_parallel", bm_files)
        bm_work = bm_dir / "work"
        bm_state = bm_dir / "state.jsonl"
        bm_manifest = write_batch_manifest(bm_dir, [
            {"src": "src/a.cpp",
             "obj": nested_obj_rel("out", "scons", "nested", "a.obj")},
            {"src": "src/b.cpp",
             "obj": nested_obj_rel("out", "scons", "nested", "b.obj")},
            {"src": "src/c.cpp",
             "obj": nested_obj_rel("out", "other", "deep", "c.obj")},
        ])
        wipe_parallel(bm_dir)
        bm_proc, bm_calls, bm_recs = h.compile(
            "native", bm_dir, bm_state,
            ["/nologo", "/c", "/std:c++20"],
            driver_opts=["--batch-manifest", str(bm_manifest), "--direct-ir",
                         "--jobs", "3", "--from-ir-batch-max", "8",
                         "--from-ir-batch-wait-ms", "2000"],
            work_dir=bm_work, use_cache=True)
        bm_objs = [
            bm_dir / "out" / "scons" / "nested" / "a.obj",
            bm_dir / "out" / "scons" / "nested" / "b.obj",
            bm_dir / "out" / "other" / "deep" / "c.obj",
        ]
        bm_gpu = [c for c in bm_calls if c.get("tool") == "gpu2exe"]
        bm_batches = [c for c in bm_gpu if "--from-ir-list" in c["argv"]]
        check("batch manifest compiles nested obj targets via parallel direct-IR batch",
              bm_proc.returncode == 0 and len(bm_recs) == 3
              and all(p.is_file() for p in bm_objs)
              and not (bm_dir / "out" / "a.obj").exists()
              and all(r.get("route") == "gpu_direct_ir" for r in bm_recs)
              and len(bm_batches) == 1
              and not [c for c in bm_calls
                       if c.get("tool") == "cl" and "/c" in c["argv"]],
              (bm_proc.returncode, bm_proc.stderr, bm_gpu, bm_recs))

        bm_daemon_var = tool_env.env_name("DRIVER_DAEMON")
        subprocess.run(
            [str(DRIVER), "--internal-daemon-stop"], cwd=str(bm_dir),
            env=clean_env(), capture_output=True, text=True,
            errors="replace", timeout=20)
        bm_warm_state = bm_dir / "warm.jsonl"
        try:
            bm_warm_state.unlink()
        except OSError:
            pass
        bm_warm_proc, bm_warm_calls, bm_warm_recs = h.compile(
            "native", bm_dir, bm_warm_state,
            ["/nologo", "/c", "/std:c++20"],
            driver_opts=["--batch-manifest", str(bm_manifest), "--direct-ir",
                         "--jobs", "3"],
            work_dir=bm_work, use_cache=True,
            env_extra={bm_daemon_var: "1"})
        bm_daemon_status = subprocess.run(
            [str(DRIVER), "--internal-daemon-status"], cwd=str(bm_dir),
            env=clean_env(), capture_output=True, text=True,
            errors="replace", timeout=20)
        subprocess.run(
            [str(DRIVER), "--internal-daemon-stop"], cwd=str(bm_dir),
            env=clean_env(), capture_output=True, text=True,
            errors="replace", timeout=20)
        check("batch manifest warm object cache bypasses resident daemon",
              bm_warm_proc.returncode == 0 and not bm_warm_calls
              and len(bm_warm_recs) == 3
              and all(r.get("route") == "cached_obj" and r.get("cache_hit") is True
                      for r in bm_warm_recs)
              and bm_daemon_status.returncode != 0,
              (bm_warm_proc.returncode, bm_warm_proc.stderr, bm_warm_calls,
               bm_warm_recs, bm_daemon_status.returncode))

        bm_pch_files = {
            "a.cpp": "int bm_pch_a() { return 1; }\n",
            "b.cpp": "int bm_pch_b() { return 2; }\n",
        }
        bm_pch_dir = make_parallel_case("batch_manifest_pch", bm_pch_files)
        bm_pch_work = bm_pch_dir / "work"
        bm_pch_state = bm_pch_dir / "state.jsonl"
        bm_pch_manifest = write_batch_manifest(bm_pch_dir, [
            {"src": "src/a.cpp", "obj": nested_obj_rel("out", "pch", "a.obj")},
            {"src": "src/b.cpp", "obj": nested_obj_rel("out", "pch", "b.obj")},
        ], name="pch_batch.json")
        bm_pch_common = ('#line 1 "shared_batch.hpp"\n'
                         "int batch_shared_decl_0 = 1;\n"
                         "int batch_shared_decl_1 = 2;\n")
        bm_pch_cfg = {"cl": {"preprocess_by_source": {
            "a.cpp": bm_pch_common + '#line 2 "a.cpp"\nint bm_pch_a_body = 1;\n',
            "b.cpp": bm_pch_common + '#line 2 "b.cpp"\nint bm_pch_b_body = 2;\n',
        }}}
        wipe_parallel(bm_pch_dir)
        bm_pch_proc, bm_pch_calls, bm_pch_recs = h.compile(
            "native", bm_pch_dir, bm_pch_state,
            ["/nologo", "/c", "/std:c++20"],
            config=bm_pch_cfg,
            driver_opts=["--batch-manifest", str(bm_pch_manifest), "--pch",
                         "--jobs", "2", "--direct-ir"],
            work_dir=bm_pch_work)
        bm_pch_front = [c for c in bm_pch_calls if c.get("tool") == "front"]
        bm_pch_emit = [c for c in bm_pch_front if "--emit-pch" in c["argv"]]
        bm_pch_use = [c for c in bm_pch_front if "--use-pch" in c["argv"]]
        check("batch manifest feeds PCH and direct-IR batch path",
              bm_pch_proc.returncode == 0 and len(bm_pch_recs) == 2
              and all(r.get("route") == "gpu_direct_ir"
                      and r.get("pch_used") is True for r in bm_pch_recs)
              and len(bm_pch_emit) == 1 and len(bm_pch_use) == 2
              and all((bm_pch_dir / "out" / "pch" / (n + ".obj")).is_file()
                      for n in ("a", "b")),
              (bm_pch_proc.returncode, bm_pch_proc.stderr, bm_pch_front,
               bm_pch_recs))

        bm_bad_dir = make_parallel_case(
            "batch_manifest_bad", {"a.cpp": "int bm_bad() { return 1; }\n"})
        bm_bad_work = bm_bad_dir / "work"
        bm_missing_proc, bm_missing_calls, _ = h.compile(
            "native", bm_bad_dir, bm_bad_dir / "missing.jsonl",
            ["/nologo", "/c"],
            driver_opts=["--batch-manifest", "missing_manifest.json"],
            work_dir=bm_bad_work)
        bm_bad_manifest = bm_bad_dir / "bad.json"
        bm_bad_manifest.write_text(
            json.dumps([{"src": "src/a.cpp", "obj": 7}]), encoding="utf-8")
        bm_bad_proc, bm_bad_calls, _ = h.compile(
            "native", bm_bad_dir, bm_bad_dir / "bad.jsonl",
            ["/nologo", "/c"],
            driver_opts=["--batch-manifest", str(bm_bad_manifest),
                         "--jobs", "2"],
            work_dir=bm_bad_work)
        check("batch manifest validates file and src/obj pairs",
              bm_missing_proc.returncode == 2
              and "batch manifest" in bm_missing_proc.stderr
              and not bm_missing_calls
              and bm_bad_proc.returncode == 2
              and "batch manifest" in bm_bad_proc.stderr
              and not bm_bad_calls,
              (bm_missing_proc.returncode, bm_missing_proc.stderr,
               bm_missing_calls, bm_bad_proc.returncode, bm_bad_proc.stderr,
               bm_bad_calls))

    failed = [r for r in results if not r[1]]
    for name, ok, detail in results:
        if not ok:
            print("FAIL: %s :: %s" % (name, str(detail)[:600]))
    print("%d/%d checks passed" % (len(results) - len(failed), len(results)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
