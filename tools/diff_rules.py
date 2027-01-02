#!/usr/bin/env python3
"""Compare all rules on the installed std and committed Zig sources in local checkouts."""

import argparse
import io
import json
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SKIP_DIRS = {
    "vendor", "vendored", "third_party", "third-party", "thirdparty", "deps", "node_modules",
    "gen", "generated", "dist", "target", "zig-cache", "zig-out", "zig-pkg",
    "secret", "secrets", "credentials",
}


def git(repo, *args, **kwargs):
    return subprocess.check_output(
        ["git", "--no-lazy-fetch", "--no-optional-locks", *args], cwd=repo, **kwargs
    )


def sources(repo):
    # Git normally treats a force-added file as tracked even if an ignore matches it.
    paths = ["*.zig", "build.zig.zon"]
    for attr in ("linguist-generated", "linguist-vendored"):
        paths.extend([f":(exclude,attr:{attr})*", f":(exclude,attr:{attr}=true)*"])
    tracked = git(repo, "ls-files", "-zc", "--", *paths)
    ignored = git(repo, "ls-files", "-zci", "--exclude-standard", "--", *paths)
    return set(tracked.split(b"\0")) - set(ignored.split(b"\0"))


def snapshot(repo, dest, base=None):
    if not (repo / ".git").exists():
        raise ValueError(f"not a checkout root: {repo}")
    ref = base if base is not None else "HEAD"
    commit = git(repo, "rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}").strip()
    # Only the ziglint baseline needs build inputs such as the embedded rule docs.
    allowed = sources(repo) if base is None else None
    roots = [] if base is None else ["build.zig", "build.zig.zon", "site.zig", "src"]
    files = {}
    for entry in git(repo, "ls-tree", "-rz", commit, "--", *roots).split(b"\0")[:-1]:
        meta, name = entry.split(b"\t", 1)
        mode, _, oid = meta.split()
        if mode not in (b"100644", b"100755"):
            continue
        path = Path(os.fsdecode(name))
        if allowed is not None:
            if name not in allowed or any(p.startswith(".") or p.lower() in SKIP_DIRS for p in path.parts):
                continue
            if re.search(r"(^|[._-])(gen|generated|secrets?|credentials)([._-]|$)", path.stem.lower()):
                continue
        files[path] = oid
    if base is not None and Path("build.zig") not in files:
        raise ValueError(f"no build.zig at {base}")
    if not any(path.suffix == ".zig" for path in files):
        raise ValueError(f"no tracked Zig sources in {repo}")

    # Read only regular blobs, never worktree links, dirty files or checkout filters.
    dest.mkdir()
    request = b"\n".join(files.values()) + b"\n"
    blobs = io.BytesIO(git(repo, "cat-file", "--batch", input=request))
    for path in files:
        _, _, size = blobs.readline().split()
        target = dest / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(blobs.read(int(size)))
        if blobs.read(1) != b"\n":
            raise ValueError(f"incomplete blob for {path}")
    label = repo.name if base is None else f"ziglint {base}"
    print(f"{label} {commit.decode()[:12]}: {len(files)} files", file=sys.stderr)


def build(source, prefix):
    command = ["zig", "build", "-j1", "-Doptimize=fast", "--prefix", prefix]
    subprocess.run(command, cwd=source, check=True)
    binary = prefix / "bin/ziglint"
    index = subprocess.check_output([binary, "--list-rules"], cwd=prefix, env={"NO_COLOR": "1"})
    rules = index.decode().splitlines()
    if not rules or not all(re.match(r"^Z[0-9]+\s", line) for line in rules):
        raise ValueError(f"invalid rule list from {binary}")
    # Each version knows its own rules, even when a branch adds or removes one.
    only = ["--only=" + line.split()[0] for line in rules]
    return [binary, "--format=json", *only], Counter(rules)


def diagnostics(command, std, root):
    # No HOME or package cache: imports can use the snapshot and this std.
    run = [*command, "--zig-lib-path", std.parent, root]
    result = subprocess.run(run, env={}, capture_output=True, check=False)
    # Exit 1 also covers invalid arguments, config errors and partial directory walks.
    expected = 1 if result.stdout else 0
    if result.stderr or result.returncode != expected:
        detail = result.stderr.decode().strip() or "unexpected diagnostic output"
        raise ValueError(f"{command[0]} on {root.name}: exit {result.returncode}: {detail}")
    findings = Counter()
    for line in result.stdout.splitlines():
        item = json.loads(line)
        # The CLI relativizes paths to the nearest build.zig, if one exists.
        path = Path(item["path"])
        if (ROOT / path).is_relative_to(root):
            path = (ROOT / path).relative_to(root)
        location = f"{root.name}/{path}:{item['line']}:{item['column']}"
        findings[f"{item['code']} {location}: {item['message']!r}"] += 1
    return findings


def diff(before, after):
    for sign, delta in [("-", before - after), ("+", after - before)]:
        for line in sorted(delta.elements()):
            print(sign, line)
    return before != after


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="main", help="local ziglint revision (default: main)")
    parser.add_argument("repos", nargs="+", type=Path, help="local Git checkout roots")
    args = parser.parse_args()
    scratch = ROOT / ".zig-cache"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch, prefix="diff-rules-") as tmp:
        work = Path(tmp)
        snapshot(ROOT, work / "base", args.base)
        corpus = work / "corpus"
        corpus.mkdir()
        # Stop config and package lookup before they reach the enclosing ziglint checkout.
        (corpus / ".ziglint.zon").write_text(".{}\n")
        (corpus / "build.zig.zon").write_text(".{}\n")
        roots = []
        for repo in args.repos:
            root = corpus / repo.resolve().name
            snapshot(repo, root)
            roots.append(root)
        env = subprocess.check_output(["zig", "env"], cwd=ROOT, text=True)
        match = re.search(r'^\s*\.std_dir = "([^"]+)"', env, re.MULTILINE)
        if not match or not (Path(match[1]) / "std.zig").is_file():
            raise ValueError("zig env did not locate std/std.zig")
        std = Path(match[1]).resolve()
        baseline, old_rules = build(work / "base", work / "before")
        branch, new_rules = build(ROOT, work / "after")
        changed = diff(old_rules, new_rules)
        for root in [std, *roots]:
            before = diagnostics(baseline, std, root)
            after = diagnostics(branch, std, root)
            print(f"{root.name}: {before.total()} -> {after.total()} diagnostics", file=sys.stderr)
            changed |= diff(before, after)
        if not changed:
            print("No differences.")
        return int(changed)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, TypeError) as error:
        print(f"diff-rules: {error}", file=sys.stderr)
        sys.exit(2)
