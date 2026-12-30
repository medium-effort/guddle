#!/usr/bin/env python3
"""Blocks commits and pushes that contain something that should not be public.

  python scripts/check_public.py --staged           what is about to be committed
  python scripts/check_public.py --range A..B       every commit in a range
  python scripts/check_public.py --all              every tracked file

Personal terms (names, addresses, machine names) are read from the untracked file
.git/private-terms.txt, one per line, so that they never appear in the repository.
Enable the hooks once per clone:  git config core.hooksPath .githooks
"""
import os
import re
import subprocess
import sys

MAX_BYTES = 400_000
HEADERS, HEADERS_MAX_BYTES, HEADERS_EXT = "mingw/", 450_000, {".rh", ".inl", ""}  # MinGW-w64, see mingw/README.md
TEXT_EXT = {".c", ".h", ".cu", ".cuh", ".hpp", ".cpp", ".asm", ".md", ".py", ".ps1", ".cmd", ".sh", ".txt", ".yml", ".yaml", ".json", ".expected", ".svg"}
NAMES = {"LICENSE", "NOTICE", "Makefile", ".gitignore", ".gitattributes", "pre-commit", "pre-push"}
BINARY_OK = {"docs/upstream/banner.png", "assets/banner.png", "assets/quake-doom.png"}
RULES = [
    ("private key", r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    ("GitHub token", r"\b(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,})"),
    ("API key", r"\b(sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[A-Za-z0-9-]{10,}|hf_[A-Za-z0-9]{30,})"),
    ("password or secret", r"(?i)\b(password|passwd|secret|api_?key|access_?token)\b\s*[:=]\s*[\"'][^\"'\s]{8,}[\"']"),
    ("home folder path", r"(?i)([A-Z]:[\\/]+Users[\\/]+(?!<|%|\$|you\b|name\b)[\w.-]+|/home/(?!<|user\b|runner\b)[\w.-]+/|/c/Users/[\w.-]+)"),
    ("email address", r"\b[A-Za-z0-9._%+-]+@(?!users\.noreply\.github\.com|example\.)[A-Za-z0-9-]+\.(com|net|org|de|io|dev|me|eu)\b"),
]


def git(*args, binary=False):
    out = subprocess.run(["git", *args], check=True, capture_output=True).stdout
    return out if binary else out.decode("utf-8", "replace")


def private_terms():
    path = os.path.join(git("rev-parse", "--git-common-dir").strip(), "private-terms.txt")
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        return [t.strip().lower() for t in f if t.strip()]


def check_text(where, text, terms):
    found = []
    for n, line in enumerate(text.splitlines(), 1):
        found += [f"{where}:{n}: {what}" for what, rx in RULES if re.search(rx, line)]
        found += [f"{where}:{n}: personal term" for t in terms if t in line.lower()]
    return found


def check_blob(path, data, terms):
    found = check_text(f"{path} (file name)", path, terms)
    if path in BINARY_OK:
        return found
    base = os.path.basename(path)
    headers = path.startswith(HEADERS)
    ext = os.path.splitext(base)[1].lower()
    if base not in NAMES and ext not in TEXT_EXT and not (headers and ext in HEADERS_EXT):
        found.append(f"{path}: file type is not on the allowed list")
    if len(data) > (HEADERS_MAX_BYTES if headers else MAX_BYTES) and not path.startswith("src/"):
        found.append(f"{path}: {len(data):,} bytes is over the size limit")
    if b"\0" in data:
        found.append(f"{path}: binary content")
    return found + check_text(path, data.decode("utf-8", "replace"), terms)


def names(*args):
    return [p for p in git(*args, "-z").split("\0") if p]


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "--all"
    terms = private_terms()
    if terms is None:
        print("check_public: .git/private-terms.txt is missing, so personal terms cannot be checked", file=sys.stderr)
        return 1
    found = []
    if mode == "--staged":
        for var in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
            if "@users.noreply.github.com>" not in git("var", var):
                found.append(f"{var}: commit address is not a GitHub no-reply address")
        for p in names("diff", "--cached", "--name-only", "--diff-filter=ACMRT"):
            found += check_blob(p, git("show", f":{p}", binary=True), terms)
    elif mode == "--range":
        for c in git("rev-list", *sys.argv[2:]).split():
            for addr in git("show", "-s", "--format=%ae%n%ce", c).split():
                if not addr.endswith("@users.noreply.github.com"):
                    found.append(f"commit {c[:8]}: address is not a GitHub no-reply address")
            found += check_text(f"commit {c[:8]} message", git("show", "-s", "--format=%B", c), terms)
            for p in names("diff-tree", "--root", "--no-commit-id", "-r", "--name-only", "--diff-filter=ACMRT", c):
                found += check_blob(p, git("show", f"{c}:{p}", binary=True), terms)
    else:
        for p in names("ls-files"):
            with open(p, "rb") as f:
                found += check_blob(p, f.read(), terms)
    for line in sorted(set(found)):
        print("BLOCKED " + line, file=sys.stderr)
    if not found:
        print("check_public: nothing private found")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
