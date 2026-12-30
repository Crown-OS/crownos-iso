"""Check the systemd-boot form of crownos-esp-kernel in a scratch directory.

Stubs replace mountpoint, df, pacman and mkinitcpio. ukify is a stub too, except
in the test that builds a real image: it runs when ukify and the aarch64 stubs
of systemd are present (CROWNOS_UKIFY and CROWNOS_UKI_STUBS can name them).
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
PROGRAM = ROOT / "packaging/boot/systemd-boot/bin/crownos-esp-kernel"
SNAPDRAGON = ROOT / "packaging/crownos-platform/snapdragon"
VERSION = "7.4.0-4-aarch64-ARCH"
# The file name of a device tree and its first compatible string. systemd knows
# the boards lenovo,known and lenovo,other-name.
BOARDS = {
    "x1e80100-known": "lenovo,known",
    "x1e80100-known-el2": "lenovo,known",
    "x1e80100-unknown": "lenovo,known-by-nobody",
    "sc8280xp-renamed": "lenovo,other-name",
    "sdm850-other": "sdm,other-soc",
    "x1e80100-blocked": "vendor,blocked",
    "x1e80100-substring": "otherlenovo,known",
}
STUBS = {
    "mountpoint": '[[ -z ${UNMOUNTED:-} ]]',
    "df": 'printf "Avail\\n%s\\n" "${FREE_BYTES:-1000000000}"',
    "sync": "true",
    "fdtget": '[[ $1 == -t && $2 == s && $4 == / && $5 == compatible ]] || exit 1; cut -b 2- "$3" | tr "\\000" " "',
    "pacman": f'[[ "$*" == "-Qql linux-aarch64" ]] || exit 1; printf "/boot/Image\\n/usr/lib/modules/\\n/usr/lib/modules/{VERSION}/\\n/usr/lib/modules/{VERSION}/kernel/\\n"',
    "mkinitcpio": '[[ -n ${NO_INITRAMFS:-} ]] || echo "initramfs $2 ${GENERATION:-1}" >"$4"; exit "${MKINITCPIO_STATUS:-0}"',
    "ukify": 'for a; do [[ $a == --output=* ]] && out=${a#*=}; done; [[ -z ${UKIFY_FAILS:-} ]] || exit 1; printf "%s\\n" "$@" | grep -v "^--output\\|^--initrd" >"$out"; for a; do case $a in --initrd=*) cat "${a#*=}" >>"$out" ;; esac; done',
}


class UkiTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name)
        self.system, self.esp = self.work / "system", self.work / "efi"
        self.images = self.esp / "EFI/Linux"
        self.current = self.images / "crownos.efi"
        self.rollback = self.images / "crownos-rollback.efi"
        self.addon = self.images / "crownos-rollback.efi.extra.d/recover.addon.efi"
        self.loader = self.esp / "loader/loader.conf"
        self.esp.mkdir()
        self.write("boot/Image", "kernel")
        self.write("etc/kernel/cmdline", "root=PARTUUID=abc rw quiet\n")
        self.write("usr/lib/crownos/os-release", 'ID=crownos\nPRETTY_NAME="CrownOS 1.0.0"\n')
        self.tools = self.work / "tools"
        self.tools.mkdir()
        for name, body in STUBS.items():
            (self.tools / name).write_text(f"#!/usr/bin/env bash\n{body}\n")
            (self.tools / name).chmod(0o755)

    def write(self, path, text):
        file = self.system / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def run_program(self, *arguments, **environment):
        return subprocess.run([PROGRAM, *arguments], text=True, capture_output=True, env={
            **os.environ, "PATH": f"{self.tools}:{os.environ['PATH']}", "TMPDIR": str(self.work),
            "CROWNOS_ESP": str(self.esp), "CROWNOS_SYSROOT": str(self.system), **environment})

    def succeed(self, *arguments, **environment):
        result = self.run_program(*arguments, **environment)
        self.assertEqual(result.returncode, 0, result.stderr)

    def refuse(self, message, *arguments, **environment):
        result = self.run_program(*arguments, **environment)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)

    def assert_no_leftovers(self):
        self.assertEqual(list(self.esp.rglob("*.tmp")), [])
        self.assertEqual(list(self.work.glob("crownos-esp-kernel.*")), [])

    def test_install_builds_the_image_and_makes_it_the_default(self):
        self.succeed("install")
        image = self.current.read_text()
        self.assertIn(f"--uname={VERSION}", image)
        self.assertIn(f"initramfs {VERSION} 1", image)
        self.assertNotIn("devicetree", image)
        self.assertEqual(self.loader.read_text(), "default crownos.efi\n")
        self.succeed("install")
        self.assertEqual(self.loader.read_text(), "default crownos.efi\n")
        self.assert_no_leftovers()

    def test_an_existing_default_is_kept(self):
        self.loader.parent.mkdir()
        self.loader.write_text("timeout 3\ndefault windows.conf\n")
        self.succeed("install")
        self.assertEqual(self.loader.read_text(), "timeout 3\ndefault windows.conf\n")

    def test_a_failed_install_leaves_the_old_image(self):
        self.succeed("install")
        before = self.current.read_bytes()
        for message, environment in [
            ("ukify failed", {"UKIFY_FAILS": "1"}),
            ("built no initramfs", {"NO_INITRAMFS": "1"}),
            ("no room", {"FREE_BYTES": "1"}),
            ("not mounted", {"UNMOUNTED": "1"}),
        ]:
            with self.subTest(message=message):
                self.refuse(message, "install", GENERATION="2", **environment)
                self.assertEqual(self.current.read_bytes(), before)
                self.assert_no_leftovers()

    def test_mkinitcpio_errors_install_the_image_and_are_reported(self):
        self.refuse("may be incomplete", "install", MKINITCPIO_STATUS="1", GENERATION="2")
        self.assertIn("initramfs", self.current.read_text())

    def test_a_command_line_without_a_root_is_refused(self):
        self.write("etc/kernel/cmdline", "quiet\n")
        self.refuse("names no root", "install")
        self.assertFalse(self.current.exists())

    def test_the_installed_parameters_are_kept_and_those_of_the_platform_added(self):
        self.write("etc/kernel/cmdline", "# written by the installer\nroot=PARTUUID=abc rw\n  quiet pd_ignore_unused\n")
        self.write("usr/lib/crownos/uki-cmdline", (SNAPDRAGON / "uki-cmdline").read_text())
        self.succeed("install")
        self.assertIn("--cmdline=root=PARTUUID=abc rw   quiet pd_ignore_unused clk_ignore_unused\n",
                      self.current.read_text())
        self.write("etc/kernel/cmdline", "# root=PARTUUID=abc\nrw\n")
        self.refuse("names no root", "install")

    def add_boards(self):
        for tree, compatible in BOARDS.items():
            self.write(f"boot/dtbs/qcom/{tree}.dtb", f"\1{compatible}\0qcom,soc\0model\0")
        for compatible in ("lenovo,known", "lenovo,other-name", "sdm,other-soc", "vendor,blocked"):
            self.write(f"usr/lib/systemd/boot/hwids/aa64/{compatible.replace(',', '-')}.json",
                       json.dumps({"type": "devicetree", "compatible": compatible, "hwids": []}, indent=4))
        self.write("usr/lib/crownos/uki-devicetrees", "lenovo,known\nlenovo,other-name\n")

    def test_each_board_that_the_stub_can_select_goes_into_the_image(self):
        self.add_boards()
        self.succeed("install")
        trees = [Path(line).name for line in self.current.read_text().splitlines()
                 if line.startswith("--devicetree-auto")]
        self.assertEqual(sorted(trees), ["sc8280xp-renamed.dtb", "x1e80100-known.dtb"])
        self.write("usr/lib/crownos/uki-devicetrees", "vendor,unsupported\n")
        self.refuse("no device tree", "install")

    def test_blocked_board_and_missing_board_list_cannot_replace_a_working_kernel(self):
        self.add_boards()
        self.write("usr/lib/crownos/platform", "snapdragon\n")
        self.succeed("install")
        before = self.current.read_bytes()
        self.write("sys/firmware/devicetree/base/compatible", "vendor,blocked\0qcom,soc\0")
        self.refuse("no device tree for this computer", "install", GENERATION="2")
        (self.system / "usr/lib/crownos/uki-devicetrees").unlink()
        self.refuse("missing Snapdragon board list", "install", GENERATION="2")
        self.assertEqual(before, self.current.read_bytes())

    def test_a_kernel_without_the_tree_of_this_computer_is_refused(self):
        self.add_boards()
        compatible = "sys/firmware/devicetree/base/compatible"
        self.write(compatible, "lenovo,known\0qcom,soc\0")
        self.succeed("install")
        before = self.current.read_bytes()
        (self.system / "boot/dtbs/qcom/x1e80100-known.dtb").unlink()
        self.refuse("no device tree for this computer (lenovo,known)", "install", GENERATION="2")
        self.assertEqual(self.current.read_bytes(), before)
        self.assert_no_leftovers()

    def test_the_media_and_the_installed_system_agree(self):
        media = ROOT.parent / "crownos-snapdragon/media.toml"
        if not media.exists():
            self.skipTest("crownos-snapdragon is not cloned beside this repository")
        document = tomllib.loads(media.read_text())

        def lines(name):
            return [line for line in (SNAPDRAGON / name).read_text().splitlines() if line and line[0] != "#"]

        self.assertEqual(lines("uki-cmdline"), document["kernel"]["arguments"])
        modules = subprocess.run(["bash", "-c", 'source "$1"; printf "%s\\n" "${MODULES[@]}"', "bash",
                                  SNAPDRAGON / "mkinitcpio.conf"], check=True, capture_output=True, text=True).stdout
        self.assertEqual(modules.split(), document["kernel"]["initramfs_modules"])
        self.assertEqual(set(lines("uki-devicetrees")),
                         {m["compatible"] for m in document["machine"] if m["status"] != "blocked"})
        firmware = (media.parent / "config/media.list").read_text().splitlines()
        installed = (ROOT / "packages/platforms/snapdragon/platform.list").read_text().splitlines()
        self.assertLessEqual({name for name in firmware if name and not name.startswith("#")}, set(installed))

    def test_an_update_and_a_rollback(self):
        self.succeed("install", GENERATION="1")
        first = self.current.read_bytes()
        self.succeed("keep")
        self.succeed("rollback-entry", "7")
        self.assertIn("--cmdline=crownos.recover=7", self.addon.read_text())
        self.succeed("install", GENERATION="2")
        self.assertNotEqual(self.current.read_bytes(), first)
        self.assertEqual(self.rollback.read_bytes(), first)
        self.succeed("restore")
        self.assertEqual(self.current.read_bytes(), first)

    def test_keep_never_leaves_the_new_copy_with_the_old_snapshot(self):
        self.succeed("install")
        self.succeed("keep")
        self.succeed("rollback-entry", "7")
        self.succeed("install", GENERATION="2")
        self.succeed("keep")
        self.assertFalse(self.addon.exists())
        self.assertEqual(self.rollback.read_bytes(), self.current.read_bytes())

    def test_keep_without_room_leaves_the_rollback(self):
        self.succeed("install")
        self.succeed("keep")
        self.succeed("rollback-entry", "7")
        self.succeed("install", GENERATION="2")
        rollback, addon = self.rollback.read_bytes(), self.addon.read_bytes()
        self.refuse("no room", "keep", FREE_BYTES="10")
        self.assertEqual((self.rollback.read_bytes(), self.addon.read_bytes()), (rollback, addon))

    def test_rollback_commands_check_their_input(self):
        self.refuse("nothing to keep", "keep")
        self.refuse("nothing to restore", "restore")
        self.refuse("run keep first", "rollback-entry", "7")
        for snapshot in ("", "0", "7 init=/bin/sh", "x"):
            self.refuse("not a snapshot number", "rollback-entry", snapshot)
        self.assertEqual(self.run_program("rollback-entry").returncode, 64)
        self.assertEqual(self.run_program().returncode, 64)

    def test_remove_deletes_the_image_and_the_addon(self):
        self.succeed("install")
        self.succeed("keep")
        self.succeed("rollback-entry", "7")
        self.succeed("remove-rollback-entry")
        self.assertEqual([file.name for file in self.images.iterdir()], ["crownos.efi"])

    def use_real_ukify(self):
        ukify = os.environ.get("CROWNOS_UKIFY") or shutil.which("ukify")
        stubs = Path(os.environ.get("CROWNOS_UKI_STUBS", "/usr/lib/systemd/boot/efi"))
        if not ukify or not (stubs / "linuxaa64.efi.stub").exists() or not (stubs / "addonaa64.efi.stub").exists():
            self.skipTest("ukify and the aarch64 stubs of systemd are not installed")
        (self.tools / "ukify").unlink()
        (self.tools / "ukify").symlink_to(ukify)
        for stub in ("linuxaa64.efi.stub", "addonaa64.efi.stub"):
            target = self.system / "usr/lib/systemd/boot/efi" / stub
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(stubs / stub, target)
        return ukify, stubs

    def test_a_real_ukify_builds_both_images(self):
        ukify, stubs = self.use_real_ukify()
        # ukify reads the kernel as a PE file, so a small one stands in for it.
        shutil.copy(stubs / "addonaa64.efi.stub", self.system / "boot/Image")
        self.succeed("install")
        self.succeed("keep")
        self.succeed("rollback-entry", "12")
        inspect = json.loads(subprocess.run([ukify, "--json=short", "inspect", self.rollback],
                                            check=True, capture_output=True, text=True).stdout)
        self.assertEqual(inspect[".cmdline"]["text"].strip(), "root=PARTUUID=abc rw quiet")
        self.assertIn("CrownOS 1.0.0", inspect[".osrel"]["text"])
        self.assertEqual(inspect[".uname"]["text"], VERSION)
        addon = self.addon.read_bytes()
        self.assertRegex(addon, rb"crownos\.recover=12\b")
        self.assertEqual(addon[:2], b"MZ")

    def test_the_installed_kernel_contains_only_the_snapdragon_media_boards(self):
        packages = os.environ.get("CROWNOS_ARM_FIXTURES")
        if not packages:
            self.skipTest("set CROWNOS_ARM_FIXTURES to the extracted ARM packages")
        self.use_real_ukify()
        (self.tools / "fdtget").unlink()
        packages = Path(packages).resolve()
        shutil.copy(packages / "linux/boot/Image", self.system / "boot/Image")
        for relative, package in (("boot/dtbs", "linux"), ("usr/lib/systemd/boot/hwids", "systemd")):
            (self.system / relative).symlink_to(packages / package / relative, target_is_directory=True)
        for name in ("uki-cmdline", "uki-devicetrees"):
            self.write(f"usr/lib/crownos/{name}", (SNAPDRAGON / name).read_text())
        self.write("usr/lib/crownos/platform", "snapdragon\n")
        self.write("sys/firmware/devicetree/base/compatible", "lenovo,thinkpad-t14s-lcd\0qcom,x1e80100\0")
        self.succeed("install")
        with patch.object(sys, "path", [str(ROOT.parent / "crownos-arm/scripts"), *sys.path]):
            from arm_media import descriptor, verification

            platform = descriptor.load(ROOT.parent / "crownos-snapdragon")
            verification.check_unified_kernel(self.current.read_bytes(), platform, "testing",
                                              ["root=PARTUUID=abc", "rw", "quiet"])
        self.succeed("keep")
        self.succeed("rollback-entry", "12")
        self.assertEqual(self.current.read_bytes(), self.rollback.read_bytes())


if __name__ == "__main__":
    unittest.main()
