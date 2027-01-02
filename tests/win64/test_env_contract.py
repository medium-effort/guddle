#!/usr/bin/env python3
"""Static checks for the env contract, resolver, and generated C++ header."""
from __future__ import annotations

import copy
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import gen_tool_env  # noqa: E402
import tool_env  # noqa: E402
import toolchain_paths  # noqa: E402


def main():
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok), str(detail)[:600]))

    contract = tool_env.contract()
    check("contract validates", not tool_env.validate_contract(), tool_env.validate_contract())
    check("generator validation passes", not gen_tool_env.validate(contract),
          gen_tool_env.validate(contract))
    check("canonical prefix examples",
          tool_env.canonical_prefix("gpu2exe") == "GPU2EXE_"
          and tool_env.canonical_prefix("guddle") == "GUDDLE_"
          and tool_env.canonical_prefix("my-tool") == "MY_TOOL_")
    check("default resolver agrees with contract",
          tool_env.tool_name({}) == contract["default_tool_name"]
          and tool_env.env_prefix({}) == tool_env.canonical_prefix(contract["default_tool_name"]))
    env = {tool_env.TOOL_NAME_ENV: "my-tool"}
    check("bootstrap changes prefix and canonical names",
          tool_env.tool_name(env) == "my-tool"
          and tool_env.env_prefix(env) == "MY_TOOL_"
          and tool_env.env_name("ROOT", env) == "MY_TOOL_ROOT")
    check("canonical env name wins over legacy alias",
          tool_env.raw_env("EXE", {"GPU2EXE_EXE": "canonical", "GPU2EXE": "legacy"}) == "canonical"
          and tool_env.env_names("EXE", env)[0] == "MY_TOOL_EXE")
    legacy_env = {tool_env.TOOL_NAME_ENV: "my-tool", "GPU2EXE_ROOT": "legacy-root"}
    check("legacy aliases remain readable after rename",
          tool_env.raw_env("ROOT", legacy_env) == "legacy-root"
          and "GPU2EXE_ROOT" in tool_env.env_names("ROOT", legacy_env)
          and "GPU2EXE_ROOT" in tool_env.legacy_names("ROOT"))
    check("bool and cache-key resolution",
          not tool_env.get_bool("COMDAT_MEMO", {"GPU2EXE_COMDAT_MEMO": "0"})
          and tool_env.get_bool("COMDAT_MEMO", {})
          and dict(tool_env.cache_key_env_pairs({"GPU2EXE_COMDAT_MEMO": "0"}))["COMDAT_MEMO"] == "0")
    check("env_is_set sees present empty values",
          tool_env.env_is_set("PASSES", {"GPU2EXE_PASSES": ""})
          and not tool_env.env_is_set("PASSES", {}))
    forwarded = tool_env.forwarded_env_names()
    check("forwarded env includes fixed PATH and server toggles",
          "PATH" in forwarded
          and "GPU2EXE_COMDAT_MEMO" in forwarded
          and "GPU2EXE_COMDAT_MEMO_MB" in forwarded
          and "GPU2EXE_COMDAT_MEMO_STATS" in forwarded
          and "GPU2EXE_PASSES" in forwarded
          and "GPU2EXE_SERVER_MICROBATCH_MS" in forwarded)
    check("startup-scoped vars are not forwarded per request",
          "GPU2EXE_EXE" not in forwarded
          and "GPU2EXE_ROOT" not in forwarded
          and "GPU2EXE_TOOL_NAME" not in forwarded)
    check("front profile env is registered and forwarded",
          contract["vars"]["FRONT_PROFILE"]["type"] == "bool"
          and contract["vars"]["FRONT_PROFILE"]["default"] is False
          and contract["vars"]["FRONT_PROFILE_FILE"]["type"] == "path"
          and "GPU2EXE_FRONT_PROFILE" in forwarded
          and "GPU2EXE_FRONT_PROFILE_FILE" in forwarded
          and tool_env.get_bool("FRONT_PROFILE", {"GPU2EXE_FRONT_PROFILE": "1"})
          and not tool_env.get_bool("FRONT_PROFILE", {}))
    check("front server env is registered and gated",
          contract["vars"]["FRONT_SERVER"]["type"] == "bool"
          and contract["vars"]["FRONT_SERVER"]["default"] is False
          and "GPU2EXE_FRONT_SERVER" in forwarded
          and tool_env.get_bool("FRONT_SERVER", {"GPU2EXE_FRONT_SERVER": "1"})
          and not tool_env.get_bool("FRONT_SERVER", {})
          and tool_env.get_int("FRONT_SERVER_WORKERS") == 3
          and tool_env.get_int("FRONT_SERVER_IDLE_MS") == 30000
          and tool_env.get_int("FRONT_SERVER_MEM_MB") == 2048
          and tool_env.get_int("FRONT_SERVER_MAX_REQUESTS") == 256)
    check("tool env names include legacy names but no fixed OS vars",
          "GPUCC_TRACE" in tool_env.tool_env_names()
          and "GPU2EXE_ROOT" in tool_env.tool_env_names()
          and "PATH" not in tool_env.tool_env_names())
    check("managed env includes fixed and legacy names",
          "PATH" in tool_env.managed_env_names()
          and "GPUCC_TRACE" in tool_env.managed_env_names()
          and "GPU2EXE_ROOT" in tool_env.managed_env_names())
    modified = copy.deepcopy(contract)
    modified["default_tool_name"] = "guddle"
    rendered = gen_tool_env.render(modified)
    check("generator default tool name is data-driven",
          'kDefaultToolName = "guddle"' in rendered)
    check("toolchain default stem reads contract",
          toolchain_paths.DEFAULT_TOOL_STEM == contract["default_tool_name"])
    current = (ROOT / "driver" / "tool_env_generated.h").read_text(encoding="utf-8")
    check("generated header is up to date", current == gen_tool_env.render(contract))

    forbidden = []
    scan = []
    for sub, exts in (("driver", (".cpp", ".h")), ("src", (".cu", ".cuh", ".cpp", ".hpp")),
                      ("scripts", (".py", ".ps1")), ("cxx", (".ps1", ".cu", ".cuh"))):
        for path in sorted((ROOT / sub).rglob("*")):
            if path.suffix not in exts or not path.is_file():
                continue
            if path.name in ("tool_env_generated.h", "tool_env.py", "gen_tool_env.py"):
                continue
            scan.append(path)
    pattern = re.compile(r'getenv\s*\(\s*"(?:GPU2EXE_|GPUCC_)|os\.environ[^\n]*(?:GPU2EXE_|GPUCC_)')
    for path in scan:
        text = path.read_text(encoding="utf-8")
        if pattern.search(text):
            forbidden.append(str(path.relative_to(ROOT)))
    check("no raw tool-prefixed env reads in production sources",
          not forbidden, forbidden)

    failed = [r for r in results if not r[1]]
    for name, ok, detail in results:
        if not ok:
            print("FAIL: %s :: %s" % (name, detail))
    print("%d/%d checks passed" % (len(results) - len(failed), len(results)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
