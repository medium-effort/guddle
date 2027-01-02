"""Generate build/build-manifest.json and build/build_info.h for gpu2exe."""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import toolchain_paths


def sha256_file(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def git_info(root):
    def run(args):
        try:
            out = subprocess.check_output(["git", "-C", str(root), *args], stderr=subprocess.DEVNULL, text=True)
            return out.strip()
        except Exception:
            return ""
    commit = run(["rev-parse", "HEAD"])
    short = run(["rev-parse", "--short", "HEAD"])
    count = run(["rev-list", "--count", "HEAD"])
    branch = run(["rev-parse", "--abbrev-ref", "HEAD"])
    dirty_out = run(["status", "--porcelain"])
    date = run(["log", "-1", "--format=%cI"])
    return {
        "commit": commit,
        "short_commit": short,
        "commit_count": int(count) if count.isdigit() else 0,
        "dirty": bool(dirty_out),
        "branch": branch,
        "date": date,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build-dir", default="build")
    ap.add_argument("--version", default="0.1.1")
    ap.add_argument("--arch", default="")
    ap.add_argument("--cuda", default="")
    ap.add_argument("--msvc", default="")
    ap.add_argument("--stem", default="", help="tool stem (single source for all artifact roles)")
    args = ap.parse_args()

    build_dir = (ROOT / args.build_dir).resolve()
    build_dir.mkdir(parents=True, exist_ok=True)
    layout = toolchain_paths.artifact_names(args.stem or None)
    roles = {
        "tool": layout["tool"],
        "compiler": layout["compiler"],
        "driver": layout["driver"],
        "front": layout["front"],
        "front_cpu": layout["front_cpu"],
        "rt_lib": layout["rt_lib"],
    }

    files = {}
    seen_rel = []
    for rel in [layout["tool"], layout["driver"], layout["front"], layout["front_cpu"],
                layout["rt_lib"], "compiler_driver.py", "toolchain_paths.py",
                "tool_env.py", "env_contract.json"]:
        if rel not in seen_rel:
            seen_rel.append(rel)
    for rel in seen_rel:
        p = build_dir / rel
        if p.is_file():
            files[rel] = {"sha256": sha256_file(p), "size": p.stat().st_size}

    # include/mingw trees: directory digest over sorted file paths
    for tree in ["include", "mingw"]:
        rootp = build_dir / tree
        if rootp.is_dir():
            digest = hashlib.sha256()
            count = 0
            for p in sorted(rootp.rglob("*")):
                if p.is_file():
                    digest.update(str(p.relative_to(rootp)).encode())
                    digest.update(sha256_file(p).encode())
                    count += 1
            files[tree + "/"] = {"sha256": digest.hexdigest(), "size": count}

    g = git_info(ROOT)
    manifest = {
        "schema": 1,
        "status": "ok",
        "version": args.version,
        "built_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "built_unix": int(time.time()),
        "git": g,
        "tool_stem": layout["stem"],
        "roles": roles,
        "toolchain": {"cuda": args.cuda, "msvc": args.msvc, "arch": args.arch},
        "files": files,
    }
    (build_dir / "build-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    dirty = "1" if g["dirty"] else "0"
    commit = g["commit"] or "unknown"
    header = (
        "#ifndef GPU2EXE_BUILD_INFO_H\n#define GPU2EXE_BUILD_INFO_H\n"
        f'#define TOOL_VERSION "{args.version}"\n'
        f'#define TOOL_BUILD_COMMIT "{commit}"\n'
        f'#define TOOL_BUILD_DIRTY {dirty}\n'
        f'#define TOOL_BUILD_CUDA "{args.cuda}"\n'
        f'#define TOOL_BUILD_MSVC "{args.msvc}"\n'
        f'#define TOOL_BUILD_ARCH "{args.arch}"\n'
        "#endif\n"
    )
    (build_dir / "build_info.h").write_text(header, encoding="utf-8")
    print("wrote", build_dir / "build-manifest.json")


if __name__ == "__main__":
    main()
