"""Build the crownos-platform packages and update an old crownos-base to the split.

Needs makepkg, fakeroot and pacman. The packages go into a scratch root, never
into the system. crownos-base of the old release is a synthetic package that
holds the files that crownos-platform-x86_64 took over, with one file that the
user edited.
"""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]
TOOLS = ("makepkg", "fakeroot", "pacman", "bsdtar", "repo-add")
ARCHITECTURES = {"x86_64": "x86_64", "mac-intel": "x86_64", "arm64": "aarch64",
                 "snapdragon": "aarch64", "apple-silicon": "aarch64"}
SNAPPER_CONFIG = "etc/snapper/configs/root"
EDITED_CONFIG = 'SUBVOLUME="/"\nNUMBER_LIMIT="99"\n'
PRESET = "usr/lib/systemd/system-preset/80-crownos.preset"
SYNTHETIC_PKGBUILD = """
pkgname={name}
pkgver={version}
pkgrel=1
arch=(any)
{fields}
package() {{ cp -R --no-preserve=ownership "$startdir/files/." "$pkgdir/"; }}
"""


def run(*command, **options):
    result = subprocess.run([str(part) for part in command], text=True, capture_output=True, **options)
    if result.returncode:
        raise AssertionError(f"{command[0]} failed:\n{result.stdout}\n{result.stderr}")
    return result.stdout


def files_of(package):
    return {name for name in run("bsdtar", "-tf", package).splitlines()
            if not name.endswith("/") and not name.startswith(".")}


def read(package, name):
    return run("bsdtar", "-qxOf", package, name)


def makepkg(directory, output, work, **environment):
    output.mkdir(parents=True)
    run("makepkg", "--force", "--nodeps", "--cleanbuild", "--noconfirm", cwd=directory, env={
        **os.environ, "PKGDEST": str(output), "BUILDDIR": str(work), "SRCDEST": str(work),
        "PKGEXT": ".pkg.tar.zst", **environment})
    [package] = output.glob("*.pkg.tar.zst")
    return package


@unittest.skipUnless(all(shutil.which(tool) for tool in TOOLS) and os.geteuid() != 0,
                     "needs makepkg, fakeroot and pacman, and a user other than root")
class SplitTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.scratch = Path(directory.name)

        def build(platform):
            return makepkg(ROOT / "packaging/crownos-platform", cls.scratch / platform, cls.scratch / f"build-{platform}",
                           CROWNOS_PLATFORM=platform, CROWNOS_VERSION="1.1.0", CARCH=ARCHITECTURES[platform])

        with ThreadPoolExecutor(2) as pool:
            cls.packages = dict(zip(ARCHITECTURES, pool.map(build, ARCHITECTURES)))

    def synthetic(self, name, version, files, fields=""):
        directory = Path(tempfile.mkdtemp(dir=self.scratch))
        for path, text in files.items():
            file = directory / "files" / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)
        (directory / "files").mkdir(exist_ok=True)
        (directory / "PKGBUILD").write_text(SYNTHETIC_PKGBUILD.format(name=name, version=version, fields=fields))
        return makepkg(directory, directory / "package", directory / "build")

    def test_each_package_identifies_its_platform(self):
        for platform, architecture in ARCHITECTURES.items():
            with self.subTest(platform=platform):
                package = self.packages[platform]
                information = read(package, ".PKGINFO")
                self.assertIn(f"arch = {architecture}\n", information)
                self.assertIn("provides = crownos-platform\n", information)
                self.assertEqual(read(package, "usr/lib/crownos/platform"), f"{platform}\n")
                self.assertIn("enable crownos-updated.service\n", read(package, PRESET))

    def test_each_platform_has_only_its_boot_files(self):
        refind, uki = "usr/bin/crownos-refind", "usr/share/libalpm/hooks/90-crownos-systemd-boot.hook"
        for platform in ("x86_64", "mac-intel"):
            files = files_of(self.packages[platform])
            self.assertLessEqual({refind, "usr/bin/crownos-esp-kernel", "usr/bin/crownos-gaming"}, files)
            self.assertNotIn(uki, files)
        for platform in ("arm64", "snapdragon"):
            files = files_of(self.packages[platform])
            self.assertLessEqual({uki, "usr/bin/crownos-esp-kernel", SNAPPER_CONFIG}, files)
            self.assertFalse({refind, "usr/bin/crownos-gaming", "usr/lib/modules-load.d/ntsync.conf"} & files)
            self.assertIn("enable crownos-recover-finish.service\n", read(self.packages[platform], PRESET))
        self.assertEqual(files_of(self.packages["apple-silicon"]), {"usr/lib/crownos/platform", PRESET})
        self.assertLessEqual({"usr/lib/crownos/uki-devicetrees", "usr/lib/crownos/uki-cmdline",
                              "etc/mkinitcpio.conf.d/crownos-snapdragon.conf"}, files_of(self.packages["snapdragon"]))

    def test_components_list_one_identity_for_each_platform(self):
        entries = tomllib.loads((ROOT / "components.toml").read_text())["package"]
        identities = {entry["name"]: entry["platforms"] for entry in entries if entry["name"].startswith("crownos-platform-")}
        self.assertEqual(identities, {f"crownos-platform-{platform}": [platform] for platform in ARCHITECTURES})

    def pacman(self, root, *arguments):
        return run("fakeroot", "pacman", "--config", root / "pacman.conf", "--root", root, "--dbpath", root / "db",
                   "--cachedir", root / "cache", "--logfile", root / "log", "--hookdir", root / "hooks",
                   "--noconfirm", *arguments)

    def test_a_plain_update_moves_the_files_and_keeps_edits(self):
        root = Path(tempfile.mkdtemp(dir=self.scratch))
        repository = root / "repository"
        for directory in ("db", "cache", "hooks", "repository"):
            (root / directory).mkdir()
        platform = self.packages["x86_64"]
        moved = files_of(platform) - {"usr/lib/crownos/platform"}
        contents = {name: read(platform, name) for name in moved}
        contents["usr/bin/crownos-esp-kernel"] = "old\n"
        old = self.synthetic("crownos-base", "1.0.0", {**contents, "usr/share/crownos/common": "1\n"},
                             f"backup=({SNAPPER_CONFIG})")
        dependencies = [line.removeprefix("depend = ") for line in read(platform, ".PKGINFO").splitlines()
                        if line.startswith("depend = ")]
        for package in (platform,
                        self.synthetic("crownos-base", "1.1.0", {"usr/share/crownos/common": "2\n"},
                                       "depends=(crownos-platform)"),
                        self.synthetic("arch-packages", "1", {}, f"provides=({' '.join(dependencies)})")):
            shutil.copy(package, repository)
        run("repo-add", "--quiet", repository / "crownos.db.tar.zst", *repository.glob("*.pkg.tar.zst"))
        (root / "pacman.conf").write_text(
            f"[options]\nArchitecture = x86_64\nSigLevel = Never\n[crownos]\nServer = file://{repository}\n")

        self.pacman(root, "-U", old)
        (root / SNAPPER_CONFIG).write_text(EDITED_CONFIG)
        self.pacman(root, "-Syu")

        installed = self.pacman(root, "-Q")
        self.assertIn("crownos-base 1.1.0-1", installed)
        self.assertIn("crownos-platform-x86_64 1.1.0-1", installed)
        for name in moved:
            self.assertTrue((root / name).is_file(), name)
            self.assertIn("crownos-platform-x86_64", self.pacman(root, "-Qo", root / name))
        self.assertNotEqual((root / "usr/bin/crownos-esp-kernel").read_text(), "old\n")
        self.assertEqual((root / SNAPPER_CONFIG).read_text(), EDITED_CONFIG)
        self.assertEqual(list(root.rglob("*.pacsave")), [])


if __name__ == "__main__":
    unittest.main()
