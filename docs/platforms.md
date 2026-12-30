# Platforms

CrownOS has five platforms. `CROWNOS_PLATFORM` selects one for the scripts, and
the default is `x86_64`. An installed system has its platform in
`/usr/lib/crownos/platform`: the ID and a newline.

| ID | Architecture | Kernel | Boot loader |
|---|---|---|---|
| `x86_64` | x86_64 | `linux` | rEFInd |
| `mac-intel` | x86_64 | `linux` | rEFInd |
| `arm64` | aarch64 | `linux-aarch64` | systemd-boot |
| `snapdragon` | aarch64 | `linux-aarch64` | systemd-boot |
| `apple-silicon` | aarch64 | from Aurora | from Aurora |

This page is about the packages. It does not say which computers are tested; see
[qualifications](../qualifications/README.md) for that.

## Packages

`crownos-base` is the same on each platform. It depends on the virtual package
`crownos-platform`. Each `crownos-platform-<id>` provides that name and
conflicts with the others, so a system has only one. The platform package has:

- `/usr/lib/crownos/platform`;
- the drivers and tools in `packages/platforms/<id>/platform.list`, as
  dependencies;
- `/usr/lib/systemd/system-preset/80-crownos.preset`: the common list and
  `<id>.preset` from `packaging/crownos-platform/systemd/`;
- the boot files and the recovery hook, but not on `apple-silicon`;
- the helpers for games and Windows apps, on x86_64 processors only.

`packaging/crownos-platform/PKGBUILD` builds all five. An x86_64 system that
updates from an older `crownos-base` gets `crownos-platform-x86_64` in the same
transaction, and pacman moves the files to it.

The lists in `packages/` are for all platforms. The lists in
`packages/platforms/<id>/` have the same names and add to them. `just check`
checks each platform.

## Pins

In `components.toml`, `asset` and `sha256` are the x86_64 package, or an `any`
package. `aarch64` is the package of the same tag for ARM. `platforms` limits an
entry; without it the entry is for all platforms.

```toml
[[package]]
name = "crownbar"
repo = "Crown-OS/crownbar"
tag = "v0.3.0"
asset = "crownbar-0.3.0-1-x86_64.pkg.tar.zst"
sha256 = "<hex>"
aarch64 = { asset = "crownbar-0.3.0-1-aarch64.pkg.tar.zst", sha256 = "<hex>" }
platforms = ["x86_64", "arm64"]
```

`pin.sh` writes both architectures when the release has them. When a release has
no ARM package, it removes the old `aarch64` pin and gives a warning.

**No ARM package is pinned now.** `just unpinned arm64` shows what is missing.
Until those releases exist, `names`, `resolve` and the image build stop for the
ARM platforms and show the same list. They do not leave out a package silently.

`manifest.sh resolve` builds some packages, so it must run on the architecture of
the platform. `packages.sh names` and `manifest.sh published` run on each
architecture. The published manifest has `platform` and `architecture`.

## The kernel image on arm64 and snapdragon

systemd-boot starts one unified kernel image (UKI). `/usr/bin/crownos-esp-kernel`
makes it. The program of the same name for rEFInd also has `install`, `keep` and
`restore`.

| Command | Does |
|---|---|
| `install` | builds the initramfs and `/efi/EFI/Linux/crownos.efi` |
| `keep` | copies `crownos.efi` to `crownos-rollback.efi` and removes the old rollback entry |
| `rollback-entry N` | makes `crownos-rollback.efi` start snapper snapshot N |
| `remove-rollback-entry` | removes `crownos-rollback.efi` and its entry |
| `restore` | copies `crownos-rollback.efi` to `crownos.efi` |

`install` puts these in the image:

- **Kernel parameters.** All the parameters in `/etc/kernel/cmdline`. It ignores
  lines that start with `#`. Then it adds each parameter in
  `/usr/lib/crownos/uki-cmdline` that is missing. On snapdragon these are
  `clk_ignore_unused` and `pd_ignore_unused`. An update does not change
  `/etc/kernel/cmdline`.
- **Device trees.** On snapdragon, the helper runs `fdtget` from `dtc`
  to read the first `compatible` string at the root of each candidate tree.
  It must match both `/usr/lib/crownos/uki-devicetrees` and a systemd hardware
  ID. The initial list contains five boards. systemd-stub selects the tree at
  each start. The helper excludes `-el2` trees because they have the same
  `compatible` strings but start only below a hypervisor. On arm64
  the firmware describes the hardware, so the image has no device tree.
- **Drivers.** `/etc/mkinitcpio.conf.d/crownos.conf` has the hooks, and
  `crownos-snapdragon.conf` has the modules for the keyboard, USB and display.

When the computer has a device tree and the new kernel has none for it,
`install` stops and does not change `crownos.efi`. When mkinitcpio reports an
error but makes an image, `install` writes `crownos.efi` and then fails: the
image can be incomplete.

A pacman hook runs `install` after each change to the kernel, the initramfs
tools or the platform package. Another hook updates systemd-boot.

The rollback entry is a systemd-stub addon,
`crownos-rollback.efi.extra.d/recover.addon.efi`, with `crownos.recover=N`. So
the rollback image stays an exact copy, with its device trees and parameters,
and `restore` does not build again.

### Contract for the installer

1. Mount the EFI partition at `/mnt/efi`.
2. Write `/mnt/etc/kernel/cmdline` with `root=` before pacstrap. The hook also
   runs during pacstrap.
3. Pacstrap the packages of `packages.sh names install-base` and of the
   manifest. The first list has `linux-aarch64` and `archlinuxarm-keyring`.
4. Install systemd-boot.
5. Run `arch-chroot /mnt /usr/bin/crownos-esp-kernel install`. Stop when it
   fails. Then check that `/mnt/efi/EFI/Linux/crownos.efi` is not empty.

Do not write `/etc/mkinitcpio.conf.d/crownos.conf`: the package owns it.
`install` adds `default crownos.efi` to `loader.conf` when that file has no
default.

The EFI partition must have room for the current image, the rollback copy
and the new image during an update. Measure the full image with the target
initramfs and device trees when you qualify each board.

### Contract for the updater

1. Take the snapper snapshot N.
2. Run `crownos-esp-kernel keep`. Stop the update when it fails.
3. Run `crownos-esp-kernel rollback-entry N`. When it fails, run
   `remove-rollback-entry` and stop.
4. Run the pacman transaction. The hook makes the new `crownos.efi`.

Do not also write a file in `/efi/loader/entries`: the menu then shows the
rollback two times. `crownos-replaced-roots` reads the addon to find the
snapshot that it must not delete.

After a rollback start, `crownos-recover-finish.service` runs `restore`.

CrownOS does not sign these images. They do not start with Secure Boot on.

## Contract for crownos-mac

The Apple silicon repository must have `crownos-platform-apple-silicon` beside
`crownos-base`. That package has the presets and no boot files.
