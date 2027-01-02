"""Cross-runner concurrency guards for gpu2exe GPU runs and nvcc builds.

Shared Windows named kernel mutexes (released by the kernel if a runner is
killed, so they cannot go stale):

    <tool>_gpu_global     GPU test runs (one per machine)
    <tool>_nvcc_global   nvcc/ptxas builds (one per machine)
    <tool>_ws_<hash>     one guarded run per workspace

<tool> is toolchain_paths.tool_name() (default: gpu2exe).

Every guarded run holds the workspace mutex first, then the machine-wide mutex
for its kind. The workspace mutex keeps building and testing the same checkout
from colliding; the global mutex serializes memory-heavy GPU runs and nvcc
builds across worktrees. --no-global-guard / no_global_guard skips only the
machine-wide mutex.

The kernel mutex is authoritative. A small JSON receipt in %TEMP% only lets a
waiting runner print who last acquired the lock; stale receipts are harmless.

Python runners:

    import gpu_guard
    with gpu_guard.acquire("gpu", workspace=ROOT):
        ...

PowerShell runners re-exec through the CLI wrapper and check the contract
GUARD_HELD variable so the nested process does not guard twice:

    python scripts/gpu_guard.py --kind nvcc --workspace <root> -- <command...>
"""
import argparse
import contextlib
import ctypes
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import time

import toolchain_paths
import tool_env


def global_names():
    prefix = toolchain_paths.tool_name()
    return {
        "gpu": prefix + "_gpu_global",
        "nvcc": prefix + "_nvcc_global",
    }


GLOBAL_NAMES = global_names()

WAIT_OBJECT_0 = 0x00000000
WAIT_ABANDONED = 0x00000080
WAIT_TIMEOUT = 0x00000102
WAIT_FAILED = 0xFFFFFFFF
INFINITE = 0xFFFFFFFF
ERROR_ACCESS_DENIED = 5

_IS_WINDOWS = sys.platform == "win32"
if _IS_WINDOWS:
    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.c_bool, ctypes.c_wchar_p]
    _kernel32.CreateMutexW.restype = ctypes.c_void_p
    _kernel32.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    _kernel32.WaitForSingleObject.restype = ctypes.c_uint32
    _kernel32.ReleaseMutex.argtypes = [ctypes.c_void_p]
    _kernel32.ReleaseMutex.restype = ctypes.c_bool
    _kernel32.CloseHandle.argtypes = [ctypes.c_void_p]
    _kernel32.CloseHandle.restype = ctypes.c_bool


def _normalize_workspace(path):
    return os.path.normpath(os.path.abspath(path)).rstrip("\\/").lower()


def workspace_mutex_name(workspace):
    digest = hashlib.sha256(_normalize_workspace(workspace).encode("utf-8")).hexdigest()
    return toolchain_paths.tool_name() + "_ws_" + digest[:16]


def receipt_path(mutex_name):
    digest = hashlib.sha256(mutex_name.encode("utf-8")).hexdigest()
    return os.path.join(tempfile.gettempdir(), toolchain_paths.tool_name() + "_guard_%s.json" % digest[:16].lower())


def read_receipt(mutex_name):
    try:
        with open(receipt_path(mutex_name), "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def _write_receipt(mutex_name, kind, label):
    data = {
        "guard": mutex_name,
        "kind": kind or "",
        "pid": os.getpid(),
        "acquired": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "runner": os.path.basename(label) if label else os.path.basename(sys.argv[0]),
    }
    path = receipt_path(mutex_name)
    tmp = "%s.%d.tmp" % (path, os.getpid())
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, separators=(",", ":"))
        os.replace(tmp, path)
    except OSError:
        with contextlib.suppress(OSError):
            os.remove(tmp)


def _remove_receipt(mutex_name):
    path = receipt_path(mutex_name)
    data = read_receipt(mutex_name)
    if data is not None and data.get("pid") != os.getpid():
        return
    with contextlib.suppress(OSError):
        os.remove(path)


def _describe_holder(mutex_name):
    data = read_receipt(mutex_name)
    if not data:
        return "holder unknown"
    pid = data.get("pid", "?")
    runner = data.get("runner", "?")
    since = data.get("acquired", "?")
    return "last holder pid=%s runner=%s since=%s" % (pid, runner, since)


def _create_mutex(name):
    # Global\ also covers a run started in another Windows session; fall back
    # to the per-session namespace when policy denies Global objects.
    for full in ("Global\\" + name, name):
        handle = _kernel32.CreateMutexW(None, False, full)
        if handle:
            return handle, full
        err = ctypes.get_last_error()
        if err != ERROR_ACCESS_DENIED:
            break
    return None, name


def _acquire_mutex(name, kind, label, timeout, quiet):
    if not _IS_WINDOWS:
        return None, name, None
    handle, full = _create_mutex(name)
    if not handle:
        if not quiet:
            print("gpu_guard: warning: could not create mutex %s; continuing without guard" % name, file=sys.stderr)
        return None, full, None
    start = time.monotonic()
    status = _kernel32.WaitForSingleObject(handle, 0)
    if status == WAIT_TIMEOUT:
        if not quiet:
            print("gpu_guard: waiting for %s (%s)" % (name, _describe_holder(name)), file=sys.stderr, flush=True)
        wait_ms = INFINITE if timeout is None else max(1, int(timeout * 1000))
        status = _kernel32.WaitForSingleObject(handle, wait_ms)
    if status in (WAIT_OBJECT_0, WAIT_ABANDONED):
        _write_receipt(name, kind, label)
        return handle, full, start
    _kernel32.CloseHandle(handle)
    if status == WAIT_TIMEOUT:
        if not quiet:
            print("gpu_guard: timed out waiting for %s" % name, file=sys.stderr)
        return None, full, None
    if not quiet:
        print("gpu_guard: warning: wait failed for %s (status %#x); continuing without guard" % (name, status), file=sys.stderr)
    return None, full, None


class Guard:
    """Holds the workspace and machine-wide kernel mutexes for a guarded run."""

    def __init__(self, kind, workspace, no_global_guard=False, label=None, timeout=None, quiet=False):
        if kind not in global_names():
            raise ValueError("unknown guard kind: %r" % (kind,))
        self.kind = kind
        self.workspace = workspace
        self.no_global_guard = no_global_guard
        self.label = label
        self.timeout = timeout
        self.quiet = quiet
        self._held = []
        self.names = []

    def _acquire(self, name):
        handle, full, start = _acquire_mutex(name, self.kind, self.label, self.timeout, self.quiet)
        self.names.append(full)
        if handle:
            self._held.append((name, handle))

    def __enter__(self):
        if self.workspace:
            self._acquire(workspace_mutex_name(self.workspace))
        if not self.no_global_guard:
            self._acquire(global_names()[self.kind])
        return self

    def __exit__(self, exc_type, exc, tb):
        while self._held:
            name, handle = self._held.pop()
            _remove_receipt(name)
            if _IS_WINDOWS and handle:
                try:
                    _kernel32.ReleaseMutex(handle)
                finally:
                    _kernel32.CloseHandle(handle)
        return False


def acquire(kind, workspace=None, no_global_guard=False, label=None, timeout=None, quiet=False):
    """Return a context manager holding the guard mutexes for kind ('gpu' or 'nvcc')."""
    return Guard(kind, workspace, no_global_guard=no_global_guard, label=label, timeout=timeout, quiet=quiet)


def _main(argv=None):
    parser = argparse.ArgumentParser(description="Run a command while holding gpu2exe concurrency guards.")
    parser.add_argument("--kind", choices=sorted(global_names()), required=True, help="gpu for GPU runs, nvcc for builds")
    parser.add_argument("--workspace", default=None, help="workspace root for the per-workspace guard")
    parser.add_argument("--no-global-guard", action="store_true", help="skip the machine-wide mutex")
    parser.add_argument("--label", default=None, help="runner name recorded in the lock receipt")
    parser.add_argument("--timeout", type=float, default=None, help="seconds to wait for each mutex (default: wait forever)")
    parser.add_argument("command", nargs=argparse.REMAINDER, help="command to run after --")
    args = parser.parse_args(argv)
    command = list(args.command)
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        parser.error("missing command after --")
    label = args.label or os.path.basename(command[0])
    with acquire(args.kind, workspace=args.workspace, no_global_guard=args.no_global_guard,
                 label=label, timeout=args.timeout):
        env = dict(os.environ)
        env[tool_env.env_name("GUARD_HELD")] = "1"
        try:
            return subprocess.run(command, env=env).returncode
        except FileNotFoundError:
            print("gpu_guard: command not found: %s" % command[0], file=sys.stderr)
            return 127


if __name__ == "__main__":
    sys.exit(_main())
