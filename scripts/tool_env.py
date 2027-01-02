"""Environment contract resolver shared by Python scripts and C++ codegen.

The single source of truth is scripts/env_contract.json.  Changing
default_tool_name there changes the default tool name and canonical environment
prefix everywhere after regenerating driver/tool_env_generated.h.
"""
from __future__ import annotations

import json
import os
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
_CONTRACT_CANDIDATES = [
    pathlib.Path(__file__).resolve().parent / "env_contract.json",
    ROOT / "scripts" / "env_contract.json",
]
CONTRACT_PATH = next((p for p in _CONTRACT_CANDIDATES if p.is_file()), _CONTRACT_CANDIDATES[0])

with CONTRACT_PATH.open("r", encoding="utf-8") as _handle:
    _CONTRACT = json.load(_handle)

DEFAULT_TOOL_NAME = str(_CONTRACT["default_tool_name"])
TOOL_NAME_ENV = str(_CONTRACT["tool_name_env"])
VARS = dict(_CONTRACT["vars"])
FIXED_ENV_NAMES = list(_CONTRACT.get("fixed", []))
TOP_LEGACY = dict(_CONTRACT.get("legacy", {}))

_FALSE_VALUES = {"0", "false", "off", "no", "disable", "disabled"}


def contract():
    return _CONTRACT


def default_tool_name():
    return DEFAULT_TOOL_NAME


def canonical_prefix(name):
    """Uppercase alphanumerics, collapse other runs to one underscore, append _."""
    out = []
    pending_sep = False
    for ch in str(name):
        if ch.isalnum():
            if pending_sep and out:
                out.append("_")
            out.append(ch.upper())
            pending_sep = False
        else:
            pending_sep = True
    text = "".join(out).strip("_")
    return (text if text else "TOOL") + "_"


def _env_mapping(env=None):
    return os.environ if env is None else env


def legacy_names(suffix):
    meta = VARS.get(suffix)
    names = []
    if meta:
        names.extend(str(name) for name in meta.get("legacy", []))
    for old_name, target in TOP_LEGACY.items():
        if target == suffix and old_name not in names:
            names.append(str(old_name))
    out = []
    seen = set()
    for name in names:
        if name and name not in seen:
            seen.add(name)
            out.append(name)
    return out


def tool_name(env=None):
    mapping = _env_mapping(env)
    raw = str(mapping.get(TOOL_NAME_ENV, "") or "").strip()
    if raw:
        return raw
    for alias in legacy_names("TOOL_NAME"):
        raw = str(mapping.get(alias, "") or "").strip()
        if raw:
            return raw
    return DEFAULT_TOOL_NAME


def env_prefix(env=None):
    return canonical_prefix(tool_name(env))


def env_name(suffix, env=None):
    if suffix not in VARS:
        raise KeyError("unknown env contract suffix: %s" % suffix)
    return env_prefix(env) + suffix


def env_names(suffix, env=None):
    if suffix not in VARS:
        raise KeyError("unknown env contract suffix: %s" % suffix)
    canonical = env_name(suffix, env)
    out = [canonical]
    seen = {canonical}
    for alias in legacy_names(suffix):
        if alias not in seen:
            seen.add(alias)
            out.append(alias)
    return out


def env_is_set(suffix, env=None):
    """True when any canonical or legacy name is present, even if its value is empty."""
    mapping = _env_mapping(env)
    return any(name in mapping for name in env_names(suffix, env))


def raw_env(suffix, env=None):
    mapping = _env_mapping(env)
    for name in env_names(suffix, env):
        value = mapping.get(name)
        if value is not None and str(value) != "":
            return str(value)
    return None


def _default_string(meta):
    if "default" not in meta:
        return None
    value = meta["default"]
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def get_string(suffix, env=None):
    raw = raw_env(suffix, env)
    if raw is not None:
        return raw
    default = _default_string(VARS[suffix])
    return "" if default is None else default


def get_path(suffix, env=None):
    return get_string(suffix, env)


def _parse_int(raw):
    text = str(raw).strip()
    if not text:
        return None
    try:
        return int(text, 10)
    except ValueError:
        try:
            return int(float(text))
        except (ValueError, OverflowError):
            return None


def get_int(suffix, env=None, default=None):
    raw = raw_env(suffix, env)
    if raw is not None:
        parsed = _parse_int(raw)
        if parsed is not None:
            return parsed
    meta = VARS[suffix]
    if "default" in meta:
        return int(meta["default"])
    if default is not None:
        return int(default)
    return 0


def get_bool(suffix, env=None):
    raw = raw_env(suffix, env)
    meta = VARS[suffix]
    if raw is None:
        return bool(meta.get("default", False))
    return raw.strip().lower() not in _FALSE_VALUES


def is_disabled(suffix, env=None):
    raw = raw_env(suffix, env)
    return raw is not None and raw.strip().lower() in _FALSE_VALUES


def normalize_value(suffix, raw):
    """Normalize one raw value using the contract type (empty means unset)."""
    if raw is None or str(raw) == "":
        return ""
    meta = VARS[suffix]
    kind = meta.get("type", "string")
    text = str(raw)
    if kind == "bool":
        return "0" if text.strip().lower() in _FALSE_VALUES else "1"
    if kind in ("int", "uint"):
        parsed = _parse_int(text)
        return str(parsed) if parsed is not None else text.strip()
    return text


def normalized_env_value(suffix, env=None):
    """Canonical scalar string used in cache keys and server config checks."""
    meta = VARS[suffix]
    kind = meta.get("type", "string")
    if kind == "bool":
        return "1" if get_bool(suffix, env) else "0"
    if kind in ("int", "uint"):
        raw = raw_env(suffix, env)
        if raw is not None:
            return normalize_value(suffix, raw)
        if "default" in meta:
            return str(int(meta["default"]))
        return ""
    raw = raw_env(suffix, env)
    if raw is not None:
        return raw
    default = _default_string(meta)
    return "" if default is None else default


def vars_in_scope(scope):
    return [suffix for suffix, meta in VARS.items() if meta.get("scope") == scope]


def forwarded_env_names(env=None):
    """Canonical fixed and tool env names included in server requests."""
    names = list(FIXED_ENV_NAMES)
    seen = set(names)
    for suffix, meta in VARS.items():
        if meta.get("scope") == "startup" or not meta.get("forward", False):
            continue
        name = env_name(suffix, env)
        if name not in seen:
            seen.add(name)
            names.append(name)
    return names


def server_start_vars():
    return vars_in_scope("server_start")


def tool_env_names(env=None):
    """Canonical and legacy names of tool/upstream variables (no fixed OS vars)."""
    names = []
    seen = set()
    for name in [TOOL_NAME_ENV]:
        if name not in seen:
            seen.add(name)
            names.append(name)
    for suffix in VARS:
        for name in env_names(suffix, env):
            if name not in seen:
                seen.add(name)
                names.append(name)
    return names


def managed_env_names(env=None):
    """Fixed OS/toolchain names plus tool variables the daemon snapshots."""
    names = []
    seen = set()
    for name in list(FIXED_ENV_NAMES) + tool_env_names(env):
        if name not in seen:
            seen.add(name)
            names.append(name)
    return names


def cache_key_env_pairs(env=None):
    pairs = []
    for suffix, meta in VARS.items():
        if meta.get("cache_key", False):
            pairs.append((suffix, normalized_env_value(suffix, env)))
    return pairs


def cache_key_env_string(env=None):
    return "\x00".join("%s=%s" % pair for pair in cache_key_env_pairs(env))


def validate_contract():
    errors = []
    if not str(_CONTRACT.get("default_tool_name", "")).strip():
        errors.append("default_tool_name is empty")
    if not str(_CONTRACT.get("tool_name_env", "")).strip():
        errors.append("tool_name_env is empty")
    required = {"type", "scope", "forward", "cache_key"}
    valid_types = {"bool", "int", "uint", "path", "string", "enum"}
    valid_scopes = {"client", "startup", "server_start"}
    for suffix, meta in VARS.items():
        missing = required - set(meta)
        if missing:
            errors.append("%s missing fields: %s" % (suffix, sorted(missing)))
        if meta.get("type") not in valid_types:
            errors.append("%s has invalid type %r" % (suffix, meta.get("type")))
        if meta.get("scope") not in valid_scopes:
            errors.append("%s has invalid scope %r" % (suffix, meta.get("scope")))
        if meta.get("scope") == "startup" and meta.get("forward", False):
            errors.append("%s is startup-scoped and cannot be forwarded per request" % suffix)
    for old_name, target in TOP_LEGACY.items():
        if target not in VARS:
            errors.append("legacy %s targets unknown suffix %s" % (old_name, target))
    return errors


def _main(argv=None):
    import argparse
    parser = argparse.ArgumentParser(description="Resolve env-contract names and values.")
    parser.add_argument("command", choices=[
        "tool-name", "prefix", "env-name", "legacy-names", "get", "get-bool",
        "get-int", "forwarded-names", "managed-names", "server-start-vars",
        "cache-key-json", "validate",
    ])
    parser.add_argument("suffix", nargs="?")
    args = parser.parse_args(argv)
    if args.command == "tool-name":
        print(tool_name())
    elif args.command == "prefix":
        print(env_prefix())
    elif args.command == "env-name":
        if not args.suffix:
            parser.error("env-name needs a suffix")
        print(env_name(args.suffix))
    elif args.command == "legacy-names":
        if not args.suffix:
            parser.error("legacy-names needs a suffix")
        for name in legacy_names(args.suffix):
            print(name)
    elif args.command == "get":
        if not args.suffix:
            parser.error("get needs a suffix")
        print(get_string(args.suffix))
    elif args.command == "get-bool":
        if not args.suffix:
            parser.error("get-bool needs a suffix")
        print("1" if get_bool(args.suffix) else "0")
    elif args.command == "get-int":
        if not args.suffix:
            parser.error("get-int needs a suffix")
        print(get_int(args.suffix))
    elif args.command == "forwarded-names":
        for name in forwarded_env_names():
            print(name)
    elif args.command == "managed-names":
        for name in managed_env_names():
            print(name)
    elif args.command == "server-start-vars":
        for suffix in server_start_vars():
            print(suffix)
    elif args.command == "cache-key-json":
        print(json.dumps(cache_key_env_pairs(), ensure_ascii=True))
    elif args.command == "validate":
        errors = validate_contract()
        if errors:
            for error in errors:
                print(error, file=sys.stderr)
            return 1
        print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(_main())
