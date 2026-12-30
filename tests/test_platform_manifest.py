"""Check that each platform resolves its own packages from one components.toml.

The scripts run in a copy of the repository with synthetic pins and a `gh` that
serves local files, so nothing is downloaded.
"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]
FAKE_GH = """#!/usr/bin/env python3
import os, shutil, sys
from pathlib import Path
arguments = sys.argv[1:]
release = Path(os.environ["FAKE_RELEASES"]) / arguments[arguments.index("--repo") + 1] / arguments[2]
if arguments[:2] == ["release", "view"]:
    print("\\n".join(sorted(file.name for file in release.iterdir())))
elif arguments[:2] == ["release", "download"]:
    name = arguments[arguments.index("--pattern") + 1]
    shutil.copy(release / name, arguments[arguments.index("--dir") + 1])
else:
    sys.exit(64)
"""
X86_SHA, ARM_SHA = "a" * 64, "b" * 64


def release_entry(name, arm=False, **extra):
    entry = {"name": name, "repo": f"Test/{name}", "tag": "v1.0.0",
             "asset": f"{name}-1.0.0-1-x86_64.pkg.tar.zst", "sha256": X86_SHA, **extra}
    if arm:
        entry["aarch64"] = {"asset": f"{name}-1.0.0-1-aarch64.pkg.tar.zst", "sha256": ARM_SHA}
    return entry


class Fixture(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name) / "iso"
        shutil.copytree(ROOT / "scripts", self.root / "scripts")
        shutil.copytree(ROOT / "packages", self.root / "packages")
        self.releases = Path(directory.name) / "releases"
        tools = Path(directory.name) / "tools"
        tools.mkdir()
        (tools / "gh").write_text(FAKE_GH)
        (tools / "gh").chmod(0o755)
        self.environment = {**os.environ, "FAKE_RELEASES": str(self.releases),
                            "PATH": f"{tools}:{os.environ['PATH']}"}
        self.environment.pop("CROWNOS_PLATFORM", None)

    def write_pins(self, *entries):
        text = subprocess.run(["python3", self.root / "scripts/toml.py", "write"], text=True, check=True,
                              input=json.dumps({"package": entries}), capture_output=True).stdout
        (self.root / "components.toml").write_text(text)

    def pins(self):
        packages = tomllib.loads((self.root / "components.toml").read_text())["package"]
        return {package["name"]: package for package in packages}

    def run_script(self, script, *arguments, platform=None):
        environment = dict(self.environment)
        if platform:
            environment["CROWNOS_PLATFORM"] = platform
        return subprocess.run([self.root / "scripts" / script, *arguments], env=environment,
                              text=True, capture_output=True)

    def names(self, kind, platform=None):
        result = self.run_script("manifest.sh", "names", kind, platform=platform)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.split()

    def build_package(self, directory, name, architecture, version="1.0.0-1", files=()):
        directory.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory() as staging:
            staging = Path(staging)
            (staging / ".PKGINFO").write_text(
                f"pkgname = {name}\npkgver = {version}\narch = {architecture}\n")
            for path, text in files:
                (staging / path).parent.mkdir(parents=True, exist_ok=True)
                (staging / path).write_text(text)
            package = directory / f"{name}-{version}-{architecture}.pkg.tar.zst"
            subprocess.run(["bsdtar", "--zstd", "-cf", package, "-C", staging,
                            *sorted(entry.name for entry in staging.iterdir())], check=True)
        return package


class NamesTest(Fixture):
    def test_a_platform_sees_only_its_packages(self):
        self.write_pins(release_entry("shared", arm=True),
                        {"name": "boot-x86", "source": "x", "platforms": ["x86_64"]},
                        {"name": "boot-arm", "source": "x", "platforms": ["arm64", "snapdragon"]})
        self.assertEqual(self.names("system"), ["shared", "boot-x86"])
        self.assertEqual(self.names("system", "arm64"), ["shared", "boot-arm"])
        self.assertEqual(self.names("system", "mac-intel"), ["shared"])

    def test_a_missing_required_arm_release_stops_the_platform(self):
        self.write_pins(release_entry("pinned", arm=True), release_entry("forgotten"))
        self.assertEqual(self.names("system"), ["pinned", "forgotten"])
        result = self.run_script("manifest.sh", "names", "system", platform="arm64")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("arm64 cannot be built: forgotten.", result.stderr)
        listed = self.run_script("manifest.sh", "unpinned", platform="arm64")
        self.assertEqual((listed.returncode, listed.stdout), (0, "forgotten system\n"))

    def test_a_missing_optional_arm_release_is_left_out_with_a_warning(self):
        self.write_pins(release_entry("pinned", arm=True), release_entry("extra", install="optional"))
        result = self.run_script("manifest.sh", "names", "all", platform="snapdragon")
        self.assertEqual((result.returncode, result.stdout), (0, "pinned\n"))
        self.assertIn("extra has no aarch64 release", result.stderr)

    def test_an_any_package_serves_each_architecture(self):
        self.write_pins(release_entry("data") | {"asset": "data-1.0.0-1-any.pkg.tar.zst"})
        self.assertEqual(self.names("system", "apple-silicon"), ["data"])

    def test_wrong_entries_are_refused(self):
        arm = {"asset": "app-1.0.0-1-aarch64.pkg.tar.zst", "sha256": ARM_SHA}
        for change, message in [
            ({"platforms": ["armv7"]}, "platforms lists some of"),
            ({"platforms": []}, "platforms lists some of"),
            ({"aarch64": {"asset": arm["asset"]}}, "needs asset and sha256"),
            ({"aarch64": arm | {"sha256": "0" * 64}}, "sha256 is not a hash"),
            ({"aarch64": arm | {"asset": "app-1.0.0-1-x86_64.pkg.tar.zst"}}, "not an aarch64 package"),
            ({"aarch64": arm | {"asset": "other-1.0.0-1-aarch64.pkg.tar.zst"}}, "not an aarch64 package"),
            ({"asset": arm["asset"]}, "goes in aarch64"),
        ]:
            with self.subTest(message=message):
                self.write_pins(release_entry("app") | change)
                result = self.run_script("manifest.sh", "names", "all")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_an_unknown_platform_is_refused(self):
        self.write_pins(release_entry("app"))
        self.assertNotEqual(self.run_script("manifest.sh", "names", "all", platform="amd64").returncode, 0)


class PublishedTest(Fixture):
    def test_the_manifest_names_its_platform_and_architecture(self):
        subprocess.run("git init -q . && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m t && git tag v1.0.0",
                       shell=True, cwd=self.root, check=True)
        for platform, architecture in [("x86_64", "x86_64"), ("mac-intel", "x86_64"), ("arm64", "aarch64"),
                                       ("snapdragon", "aarch64"), ("apple-silicon", "aarch64")]:
            with self.subTest(platform=platform):
                identity = f"crownos-platform-{platform}"
                self.write_pins(release_entry("app", arm=True), {"name": "crownos-release", "source": "x"},
                                {"name": identity, "source": "x", "platforms": [platform]})
                repository = self.root / "target" / platform
                self.build_package(repository, "app", architecture)
                self.build_package(repository, identity, architecture)
                self.build_package(repository, "crownos-release", "any", files=[
                    ("usr/lib/crownos/os-release", "VERSION_ID=1.0.0\nBUILD_ID=abc\n")])
                result = self.run_script("manifest.sh", "published", "testing", repository, platform=platform)
                self.assertEqual(result.returncode, 0, result.stderr)
                manifest = tomllib.loads(result.stdout)
                self.assertEqual((manifest["platform"], manifest["architecture"]), (platform, architecture))
                self.assertEqual(manifest["packages"], ["app", "crownos-release", identity])


class PinTest(Fixture):
    def publish(self, tag, *architectures, name="app"):
        release = self.releases / "Test" / name / tag
        for architecture in architectures:
            package = self.build_package(release, name, architecture, f"{tag[1:]}-1")
            Path(f"{package}.sha256").touch()
        return release

    def test_one_pin_takes_both_architectures(self):
        release = self.publish("v1.0.0", "x86_64", "aarch64")
        self.write_pins()
        result = self.run_script("pin.sh", "Test/app", "v1.0.0")
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        pin = self.pins()["app"]
        arm = "app-1.0.0-1-aarch64.pkg.tar.zst"
        self.assertEqual(pin["asset"], "app-1.0.0-1-x86_64.pkg.tar.zst")
        self.assertEqual(pin["aarch64"], {"asset": arm, "sha256": hashlib.sha256((release / arm).read_bytes()).hexdigest()})
        self.assertEqual(self.names("system", "arm64"), ["app"])

    def test_a_release_without_arm_drops_the_old_arm_pin(self):
        self.publish("v1.1.0", "x86_64")
        self.write_pins(release_entry("app", arm=True, platforms=["x86_64", "arm64"], allow_stale=True))
        result = self.run_script("pin.sh", "Test/app", "v1.1.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no aarch64 package for: app", result.stderr)
        pin = self.pins()["app"]
        self.assertNotIn("aarch64", pin)
        self.assertEqual((pin["platforms"], pin["allow_stale"]), (["x86_64", "arm64"], True))

    def test_an_arm_asset_joins_only_the_same_release(self):
        self.publish("v1.0.0", "x86_64", "aarch64")
        self.publish("v1.1.0", "aarch64")
        self.write_pins(release_entry("app"))
        refused = self.run_script("pin.sh", "Test/app", "v1.1.0", "app-1.1.0-1-aarch64.pkg.tar.zst")
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(self.pins()["app"], release_entry("app"))
        added = self.run_script("pin.sh", "Test/app", "v1.0.0", "app-1.0.0-1-aarch64.pkg.tar.zst")
        self.assertEqual(added.returncode, 0, added.stderr)
        pin = self.pins()["app"]
        self.assertEqual((pin["sha256"], pin["aarch64"]["asset"]), (X86_SHA, "app-1.0.0-1-aarch64.pkg.tar.zst"))

    def test_a_package_with_a_wrong_architecture_is_refused(self):
        release = self.publish("v1.0.0", "x86_64")
        shutil.copy(release / "app-1.0.0-1-x86_64.pkg.tar.zst", release / "app-1.0.0-1-aarch64.pkg.tar.zst")
        self.write_pins()
        result = self.run_script("pin.sh", "Test/app", "v1.0.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not an aarch64 package", result.stderr)


class PackageListsTest(Fixture):
    def test_each_platform_names_its_kernel_and_keys(self):
        for platform, expected, foreign in [
            ("x86_64", {"linux", "archlinux-keyring"}, "linux-aarch64"),
            ("mac-intel", {"linux", "archlinux-keyring"}, "linux-aarch64"),
            ("arm64", {"linux-aarch64", "archlinuxarm-keyring"}, "linux"),
            ("snapdragon", {"linux-aarch64", "archlinuxarm-keyring"}, "linux"),
        ]:
            with self.subTest(platform=platform):
                result = self.run_script("packages.sh", "names", "install-base", platform=platform)
                names = set(result.stdout.split())
                self.assertLessEqual(expected, names)
                self.assertNotIn(foreign, names)

    def test_a_repeat_in_one_platform_is_refused(self):
        self.write_pins(release_entry("app"))
        self.assertEqual(self.run_script("packages.sh", "check").returncode, 0)
        with (self.root / "packages/platforms/snapdragon/platform.list").open("a") as file:
            file.write("fish\n")
        result = self.run_script("packages.sh", "check")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("more than one list of snapdragon", result.stderr)


if __name__ == "__main__":
    unittest.main()
