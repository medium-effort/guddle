"""Single source of truth for toolchain artifact names, roles and layout.

The single input is the tool stem (default ``gpu2exe``).  All artifact roles are
derived from it and written into build-manifest.json by write_build_manifest.py:

    compiler/tool exe   <stem>.exe           (default gpu2exe.exe)
    hybrid driver       <stem>_driver.exe    (default gpu2exe_driver.exe)
    front               front.exe            (default stem only) / <stem>_front.exe
    front_cpu           front.cpu.exe        (default stem only) / <stem>_front_cpu.exe
    runtime library     <stem>_rt.lib        (default gpu2exe_rt.lib)

Default names stay upstream-compatible. Renaming the stem with -ExeName or the
contract TOOL_NAME variable propagates all roles automatically. Legacy names
for EXE_NAME and RT_LIB_NAME are still accepted through the env contract as
backward-compatible aliases for the corresponding role.
"""
from __future__ import annotations

import json
import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import tool_env

DEFAULT_TOOL_STEM = tool_env.default_tool_name()
ENV_TOOL_NAME = tool_env.env_name("TOOL_NAME")
ENV_EXE_NAME = tool_env.env_name("EXE_NAME")
ENV_RT_LIB_NAME = tool_env.env_name("RT_LIB_NAME")
DEFAULT_FRONT = "front.exe"
DEFAULT_FRONT_CPU = "front.cpu.exe"


def _env_value(suffix):
    raw = tool_env.raw_env(suffix)
    return raw.strip() if raw else None


def _basename(value):
    return value.replace("\\", "/").rstrip("/").split("/")[-1]


def _strip_exe(name):
    if name.lower().endswith(".exe"):
        return name[:-4]
    return name


def tool_stem(explicit=None):
    """Return the canonical tool stem (single source of truth)."""
    if explicit and str(explicit).strip():
        return _strip_exe(_basename(str(explicit).strip()))
    bootstrap = str(os.environ.get(tool_env.TOOL_NAME_ENV, "") or "").strip()
    if bootstrap:
        return _strip_exe(_basename(bootstrap))
    env_tool = _env_value("TOOL_NAME")
    if env_tool:
        return _strip_exe(_basename(env_tool))
    env_exe = _env_value("EXE_NAME")
    if env_exe:
        return _strip_exe(_basename(env_exe))
    return DEFAULT_TOOL_STEM


def artifact_names(explicit_stem=None):
    """Derive every artifact role from one stem.

    Returns a dict with keys: stem, tool, compiler, driver, driver_selftest,
    front, front_cpu, rt_lib.
    """
    stem = tool_stem(explicit_stem)
    legacy_exe = _env_value("EXE_NAME")
    legacy_rt = _env_value("RT_LIB_NAME")
    tool = _basename(legacy_exe) if legacy_exe else stem + ".exe"
    rt_lib = _basename(legacy_rt) if legacy_rt else stem + "_rt.lib"
    if stem.lower() == DEFAULT_TOOL_STEM.lower():
        front = DEFAULT_FRONT
        front_cpu = DEFAULT_FRONT_CPU
    else:
        front = stem + "_front.exe"
        front_cpu = stem + "_front_cpu.exe"
    return {
        "stem": stem,
        "tool": tool,
        "compiler": tool,
        "driver": stem + "_driver.exe",
        "driver_selftest": stem + "_driver_selftest.exe",
        "front": front,
        "front_cpu": front_cpu,
        "rt_lib": rt_lib,
    }


def manifest_roles(manifest_path):
    """Return the roles dict from a build-manifest.json, or {} when unavailable."""
    try:
        data = json.loads(pathlib.Path(manifest_path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    roles = data.get("roles") if isinstance(data, dict) else None
    if not isinstance(roles, dict):
        return {}
    out = {}
    for key, value in roles.items():
        if isinstance(key, str) and isinstance(value, str) and value.strip():
            out[key] = value.strip()
    return out


def layout_from_manifest(manifest_path, explicit_stem=None):
    """Merge derived layout with manifest role overrides."""
    layout = artifact_names(explicit_stem)
    roles = manifest_roles(manifest_path)
    for role in ("tool", "compiler", "driver", "front", "front_cpu", "rt_lib"):
        if roles.get(role):
            layout[role] = roles[role]
    return layout


# Backward-compatible helpers used by existing scripts/tests.
def tool_name():
    return tool_stem()


def exe_name():
    return artifact_names()["tool"]


def rt_lib_name():
    return artifact_names()["rt_lib"]


def driver_name():
    return artifact_names()["driver"]


def exe_path(build_dir):
    return pathlib.Path(build_dir) / exe_name()


def rt_lib_path(build_dir):
    return pathlib.Path(build_dir) / rt_lib_name()


def _main(argv=None):
    import argparse
    parser = argparse.ArgumentParser(description="Print gpu2exe toolchain artifact layout.")
    parser.add_argument("--stem", default="", help="tool stem (overrides env)")
    parser.add_argument("--layout", action="store_true", help="print artifact layout")
    parser.add_argument("--json", action="store_true", help="JSON output")
    parser.add_argument("--manifest", default="", help="merge role names from a manifest")
    args = parser.parse_args(argv)
    layout = artifact_names(args.stem or None)
    if args.manifest:
        layout = layout_from_manifest(args.manifest, args.stem or None)
    if args.json:
        print(json.dumps(layout, sort_keys=True))
    else:
        for key in ("stem", "tool", "driver", "driver_selftest", "front", "front_cpu", "rt_lib"):
            print("%s=%s" % (key, layout[key]))
    return 0


if __name__ == "__main__":
    sys.exit(_main())
