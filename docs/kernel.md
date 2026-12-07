# Kernel

The ISO and the installed systems run `linux-cachyos`. Android apps need the
kernel's binder driver, and that decides when the kernel changes
(crownos-android `docs/decisions/d1-kernel.md`).

## Binder in the CachyOS kernels

The kernel configs of the `[cachyos]` packages, read on 2026-12-07 from the
`.config` in their `-headers` packages:

| package | binder | binderfs | LTO | BTF | Rust |
|---|---|---|---|---|---|
| `linux-cachyos` 7.3.7-2 | Rust only (`ANDROID_BINDER_IPC_RUST=y`, `ANDROID_BINDER_IPC` not set) | yes (part of the Rust binder) | ThinLTO | yes | yes |
| `linux-cachyos-lts` 6.18.66-2 | C (`ANDROID_BINDER_IPC=y`) | yes (`ANDROID_BINDERFS=y`) | none | yes | yes |

Both set `ANDROID_BINDER_DEVICES` to `binder,hwbinder,vndbinder`.
`linux-cachyos-lts-nvidia-open` 6.18.66-2 is in `[cachyos]` too.

- **CachyOS builds Rust with ThinLTO and BTF.** An earlier version of this page
  said that ThinLTO and BTF rule Rust out. That is not true any more.
- **`linux-cachyos` has no C binder now.** `linux-cachyos` 7.3.1-1 had the C
  binder. 7.3.7-2 has only the Rust binder. An ISO built today ships the Rust
  binder.
- **Linux 7.4 deletes the C binder.** `linux-cachyos` keeps a binder after 7.4:
  the Rust one. Only `linux-cachyos-lts` keeps the C binder.
- **The Rust binder risk is still open.** Waydroid #2422 (ENOSPC on large
  transactions with the Rust binder) has no known cause. D1 picked the LTS
  kernel to stay on the C binder.

To read the binder options of the kernel that a build resolves to:

```sh
curl -sSfL "$(pacman -Sddp cachyos/linux-cachyos-headers)" |
    bsdtar -xOf - --include '*/build/.config' | grep -E 'BINDER|CONFIG_RUST='
```

crownos-android's `spikes/s3-platform/kernel-check.sh` prints every option
that Waydroid needs from such a config.

## The switch to linux-cachyos-lts

- **Why:** D1 keeps Android on the C binder until the Rust binder passes the
  large-transaction test of #2422.
- **What:** `linux-cachyos-lts` (6.18, C binder built in, supported until December
  2028), and `linux-cachyos-lts-nvidia-open` on NVIDIA machines.
- **When:** D1 put the switch before the first ISO on a 7.4 `linux-cachyos`.
  The C binder left `linux-cachyos` in 7.3 already, so to keep the C binder the
  switch must come before the next ISO build. If the Rust binder passes the
  large-transaction test first, `linux-cachyos` can stay. The D1 owner decides.

## What the switch touches

Every place that names the kernel moves together, in one change:

- `packages/system.list` (the kernel of the live image and of installed systems) and
  `packages/drivers.list` (its NVIDIA modules);
- `profile/airootfs/etc/mkinitcpio.d/linux-cachyos.preset`, renamed for the new
  kernel, with its `ALL_kver` and `archiso_image`;
- `profile/efiboot/loader/entries/01-crownos.conf`;
- the `vmlinuz-` and `initramfs-` names in `scripts/install-test.sh`;
- crownos-installer's `base::KERNEL`, which names the installed kernel, its
  boot entry and its mkinitcpio preset.

Binder nodes need nothing at the switch: `crownos-android-setup prepare-container`
pins them to `binder`, `vndbinder` and `hwbinder` before every container start,
on any kernel.
