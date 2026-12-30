#!/usr/bin/env python3
"""Find ARM packages for the component tags already in components.toml.

Use --audit to list availability without downloading packages. The default
--dry-run runs pin.sh on a temporary copy and prints a diff. Use --output
PATH to save a complete candidate in a new file for review. The checkout is
never modified. Missing optional assets are warnings. Exit 1 means required
assets are missing. Exit 2 means a lookup or verification failed.
"""
import argparse
from collections import defaultdict
import difflib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
PLATFORMS = ("arm64", "snapdragon", "apple-silicon")


def run(*command, platform="arm64", stdin=None):
    environment = dict(os.environ, CROWNOS_PLATFORM=platform, GH_PROMPT_DISABLED="1")
    environment.pop("manifest_cache", None)
    result = subprocess.run(command, env=environment, text=True, input=stdin, capture_output=True)
    if result.returncode:
        raise ValueError(result.stderr.strip() or f"{command[0]} failed")
    return result.stdout


def releases(work, packages):
    missing = set()
    for platform in PLATFORMS:
        output = run(work / "scripts/manifest.sh", "unpinned", platform=platform)
        missing.update(line.split()[0] for line in output.splitlines())

    groups = defaultdict(list)
    for package in packages:
        if package["name"] in missing:
            groups[package["repo"], package["tag"]].append(package)
    return groups


def assets_at(repo, tag):
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo) or not re.fullmatch(r"[\w][\w./+-]*", tag):
        raise ValueError("invalid repository or tag")
    release = json.loads(run("gh", "release", "view", tag, "--repo", repo, "--json", "tagName,assets"))
    if release["tagName"] != tag:
        raise ValueError("release tag mismatch")
    assets = {asset["name"]: asset.get("digest") for asset in release["assets"]}
    if len(assets) != len(release["assets"]):
        raise ValueError("duplicate asset names")
    return assets


def ingest(work, package, asset, digest):
    expected = ""
    if digest:
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
            raise ValueError(f"invalid digest for {asset}")
        expected = digest.removeprefix("sha256:")
    run(work / "scripts/pin.sh", package["repo"], package["tag"], asset, expected)
    pins = tomllib.loads((work / "components.toml").read_text())["package"]
    pinned = next(entry for entry in pins if entry["name"] == package["name"])
    if pinned["aarch64"]["asset"] != asset:
        raise ValueError(f"pin.sh did not pin {asset}")
    # pin.sh refreshes sibling metadata too. A bulk ARM pass only adds ARM pins.
    package["aarch64"] = pinned["aarch64"]


def audit(work, packages, metadata_only):
    groups = releases(work, packages)
    required = optional = failures = found = 0
    for (repo, tag), entries in groups.items():
        try:
            assets = assets_at(repo, tag)
        except (ValueError, KeyError, TypeError) as error:
            failures += 1
            names = ", ".join(p["name"] for p in entries)
            print(f"ERROR {repo} {tag} ({names}) {error}", file=sys.stderr)
            continue
        for package in entries:
            # The package version can differ from the tag, for example snapd.
            asset = package["asset"].removesuffix("-x86_64.pkg.tar.zst") + "-aarch64.pkg.tar.zst"
            install = package.get("install", "system")
            label = f"{repo} {tag} {install} {asset}"
            if asset not in assets:
                if install == "optional":
                    optional += 1
                else:
                    required += 1
                print(f"MISSING {label}", file=sys.stderr)
                continue
            try:
                if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9@._+:-]*", asset):
                    raise ValueError("unsafe package filename")
                if not metadata_only:
                    ingest(work, package, asset, assets[asset])
                found += 1
                print(f"{'AVAILABLE' if metadata_only else 'VERIFIED'} {label}", file=sys.stderr)
            except (ValueError, KeyError, TypeError) as error:
                failures += 1
                print(f"ERROR {label} {error}", file=sys.stderr)
    print(f"{len(groups)} releases, {found} available, {required} required missing, "
          f"{optional} optional missing, {failures} errors", file=sys.stderr)
    return 2 if failures else int(required > 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--audit", action="store_true", help="check release metadata only")
    mode.add_argument("--dry-run", action="store_true", help="verify and print a diff (default)")
    mode.add_argument("--output", type=Path, help="save a new candidate file after verification")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="arm-pins-") as temporary:
        work = Path(temporary)
        (work / "scripts").mkdir()
        for name in ("manifest.sh", "lib.sh", "repo.sh", "pin.sh", "toml.py"):
            shutil.copy(ROOT / "scripts" / name, work / "scripts")
        manifest = work / "components.toml"
        shutil.copy(ROOT / "components.toml", manifest)
        before = manifest.read_text()
        document = tomllib.loads(before)
        status = audit(work, document["package"], args.audit)
        if args.audit or status:
            return status
        after = run("python3", "-I", work / "scripts/toml.py", "write", stdin=json.dumps(document))
        manifest.write_text(after)
        for platform in PLATFORMS:
            run(work / "scripts/manifest.sh", "names", "all", platform=platform)
        if args.output:
            with args.output.open("x") as output:
                output.write(after)
        else:
            sys.stdout.writelines(difflib.unified_diff(
                before.splitlines(True), after.splitlines(True), "a/components.toml", "b/components.toml"))
        return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, KeyError) as error:
        print(f"ERROR {error}", file=sys.stderr)
        sys.exit(2)
