"""Single source of truth for the built compiler executable and runtime library names.

Defaults keep the gpu2exe brand:
    gpu2exe.exe
    gpu2exe_rt.lib

Environment overrides change the names without editing tests or scripts:
    GPU2EXE_TOOL_NAME     base name (default: gpu2exe)
    GPU2EXE_EXE_NAME      executable file name (default: <tool>.exe)
    GPU2EXE_RT_LIB_NAME   runtime library file name (default: <tool>_rt.lib)
"""
from __future__ import annotations

import os
import pathlib

DEFAULT_TOOL_NAME = "gpu2exe"
DEFAULT_EXE_NAME = DEFAULT_TOOL_NAME + ".exe"
DEFAULT_RT_LIB_NAME = DEFAULT_TOOL_NAME + "_rt.lib"

ENV_TOOL_NAME = "GPU2EXE_TOOL_NAME"
ENV_EXE_NAME = "GPU2EXE_EXE_NAME"
ENV_RT_LIB_NAME = "GPU2EXE_RT_LIB_NAME"


def _env_value(name):
    value = os.environ.get(name, "").strip()
    return value or None


def tool_name():
    """Base name used for branded artifacts and guards (default: gpu2exe)."""
    return _env_value(ENV_TOOL_NAME) or DEFAULT_TOOL_NAME


def exe_name():
    """File name of the compiler executable (default: gpu2exe.exe)."""
    return _env_value(ENV_EXE_NAME) or (tool_name() + ".exe")


def rt_lib_name():
    """File name of the runtime library (default: gpu2exe_rt.lib)."""
    return _env_value(ENV_RT_LIB_NAME) or (tool_name() + "_rt.lib")


def exe_path(build_dir):
    """Path to the compiler executable inside build_dir."""
    return pathlib.Path(build_dir) / exe_name()


def rt_lib_path(build_dir):
    """Path to the runtime library inside build_dir."""
    return pathlib.Path(build_dir) / rt_lib_name()
