"""Exercise the ARM pin audit with temporary manifests and local release files."""
import hashlib
import tomllib

if __package__:
    from .test_platform_manifest import Fixture, release_entry
else:
    from test_platform_manifest import Fixture, release_entry

LOCAL_GH = '''#!/usr/bin/env python3
import hashlib, json, os, shutil, sys
from pathlib import Path

args = sys.argv[1:]
repo, tag = args[args.index("--repo") + 1], args[2]
root = Path(os.environ["FAKE_RELEASES"])
release = root / repo / tag
with (root / "requests").open("a") as log:
    log.write(" ".join(args) + "\\n")
if not release.is_dir():
    sys.exit("release unavailable")
if args[:2] == ["release", "view"]:
    if "--jq" in args:
        print("\\n".join(f.name for f in release.iterdir()))
    else:
        assets = [{"name": f.name, "digest": "sha256:" + hashlib.sha256(f.read_bytes()).hexdigest()}
                  for f in release.iterdir()]
        if os.environ.get("CORRUPT"):
            assets[0]["digest"] = "sha256:" + "a" * 64
        print(json.dumps({"tagName": os.environ.get("WRONG_TAG", tag), "assets": assets}))
elif args[:2] == ["release", "download"]:
    name = args[args.index("--pattern") + 1]
    shutil.copy(release / name, args[args.index("--dir") + 1])
else:
    sys.exit("unexpected command")
'''


class ArmPinTest(Fixture):
    def setUp(self):
        super().setUp()
        self.releases.mkdir()
        (self.root.parent / "tools/gh").write_text(LOCAL_GH)
        self.manifest = self.root / "components.toml"
        self.candidate = self.root / "arm.toml"

    def invoke(self, *args, status=0):
        before = self.manifest.read_bytes()
        result = self.run_script("pin-arm.py", *args)
        self.assertEqual(result.returncode, status, result.stderr)
        self.assertEqual(self.manifest.read_bytes(), before)
        self.assertFalse((self.root / "components.toml.new").exists())
        return result

    def test_group_exact_releases_and_preserve_every_other_field(self):
        repo = "Test/group"
        shared = release_entry("shared", repo=repo, siblings={"lib": "b" * 40})
        arm = release_entry("arm", repo=repo, platforms=["snapdragon"], install="live")
        other = release_entry("other", repo=repo, tag="v2.0.0", platforms=["apple-silicon"],
                              asset="other-7.1-2-x86_64.pkg.tar.zst")
        self.write_pins(shared, arm, other, release_entry("already", arm=True),
                        release_entry("pc", platforms=["x86_64", "mac-intel"]),
                        release_entry("data", asset="data-1.0.0-1-any.pkg.tar.zst"),
                        {"name": "base", "source": "packaging/base"})
        expected = self.pins()
        for package in (shared, arm, other):
            path = self.build_package(self.releases / repo / package["tag"], package["name"], "aarch64",
                                      "7.1-2" if package == other else "1.0.0-1")
            expected[package["name"]]["aarch64"] = {
                "asset": path.name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
        result = self.invoke("--audit")
        self.assertIn("2 releases, 3 available", result.stderr)
        self.assertEqual(len((self.releases / "requests").read_text().splitlines()), 2)
        self.assertIn("+aarch64 =", self.invoke("--dry-run").stdout)
        self.invoke("--output", self.candidate)
        actual = tomllib.loads(self.candidate.read_text())["package"]
        self.assertEqual(actual, list(expected.values()))
        requests = (self.releases / "requests").read_text()
        self.assertNotIn("--latest", requests)
        self.assertNotIn("x86_64.pkg", requests)

    def test_report_all_missing_releases_and_allow_only_optional_absence(self):
        self.write_pins(release_entry("first"), release_entry("second", install="optional"))
        for name in ("first", "second"):
            self.build_package(self.releases / "Test" / name / "v1.0.0", name, "aarch64", "1.0.1-1")
        result = self.invoke("--output", self.candidate, status=1)
        self.assertIn("1 required missing, 1 optional missing", result.stderr)
        self.assertFalse(self.candidate.exists())
        self.build_package(self.releases / "Test/first/v1.0.0", "first", "aarch64")
        self.invoke("--output", self.candidate)
        first, second = tomllib.loads(self.candidate.read_text())["package"]
        self.assertIn("aarch64", first)
        self.assertNotIn("aarch64", second)

    def test_inaccessible_releases_wrong_tags_and_bad_downloads_fail_closed(self):
        self.write_pins(release_entry("arm"))
        self.assertIn("release unavailable", self.invoke("--audit", status=2).stderr)
        directory = self.releases / "Test/arm/v1.0.0"
        self.build_package(directory, "arm", "aarch64")
        for key, expected in (("WRONG_TAG", "tag mismatch"), ("CORRUPT", "hashes to")):
            self.environment[key] = "1"
            self.assertIn(expected, self.invoke("--output", self.candidate, status=2).stderr)
            self.environment.pop(key)
        wrong = self.build_package(directory, "arm", "x86_64")
        wrong.rename(directory / "arm-1.0.0-1-aarch64.pkg.tar.zst")
        self.assertIn("not an aarch64", self.invoke("--output", self.candidate, status=2).stderr)
        self.assertFalse(self.candidate.exists())

    def test_complete_manifest_is_a_no_op_and_cannot_be_overwritten(self):
        self.write_pins(release_entry("done", arm=True))
        self.assertEqual(self.invoke().stdout, "")
        self.assertFalse((self.releases / "requests").exists())
        self.invoke("--output", self.manifest, status=2)
