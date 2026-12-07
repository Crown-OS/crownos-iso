#!/usr/bin/env bash
# Installs an ISO unattended in QEMU with no network, then boots the installed
# disk and waits for it to come up.
#
#   install-test.sh [--android] [ISO]   [default: the newest ISO in out/]
#
# The disk starts as an empty GPT table, the smallest machine the installer
# accepts: it creates its own boot, swap and root partitions. tests/autoinstall.json reaches the
# live image through fw_cfg, which starts crownos-autoinstall.service there.
# Logs land in target/install-test/.
#
# --android installs with tests/autoinstall-android.json instead, which also
# turns on Android apps with Google Play. The install log must show the Android
# packages, the recorded choice and the enabled units. The installed system
# must start crownos-android-setup.service. The VM then powers off through the
# QEMU monitor, so the btrfs root is clean, and `btrfs restore` reads the
# root partition from a copy of it, which needs no root. setup.json must say
# that setup waits for the network the VM does not have.

set -euo pipefail
shopt -s nullglob

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

firmware=${OVMF_DIR:-/usr/share/edk2/x64}
work=$root/target/install-test
install_timeout=${INSTALL_TIMEOUT:-1800}
boot_timeout=${BOOT_TIMEOUT:-600}
setup_settle=${SETUP_SETTLE:-60}
shutdown_timeout=${SHUTDOWN_TIMEOUT:-180}

autoinstall=$root/tests/autoinstall.json
android=''
if [[ ${1:-} == --android ]]; then
    android=yes
    autoinstall=$root/tests/autoinstall-android.json
    shift
fi

iso=$(realpath -- "${1:-$(newest_iso)}")
[[ -f $iso ]] || die "no ISO to test; run \`just build\` first"
[[ -z $android ]] || require_tools btrfs partx mkfifo

booted='Reached target .*(Multi-User System|Graphical Interface)'
root_partition_type=4f68bce3-e8cd-4db1-96e7-fbcaf984b709

machine=(
    qemu-system-x86_64 -machine "q35,accel=kvm:tcg" -cpu max -m 4G -smp 4
    -nic none -display none -no-reboot
    -drive "if=pflash,format=raw,readonly=on,file=$firmware/OVMF_CODE.4m.fd"
    -drive "if=pflash,format=raw,file=$work/vars.fd"
    -drive "if=virtio,format=raw,file=$work/disk.raw"
)

prepare_disk() {
    rm -rf -- "$work"
    mkdir -p -- "$work"
    truncate -s 24G "$work/disk.raw"
    printf 'label: gpt\n' | sfdisk --quiet "$work/disk.raw"
    cp -- "$firmware/OVMF_VARS.4m.fd" "$work/vars.fd"
}

extract_live_kernel() {
    bsdtar -xf "$iso" -C "$work" --strip-components=3 \
        crownos/boot/x86_64/vmlinuz-linux-cachyos crownos/boot/x86_64/initramfs-linux-cachyos.img
}

install_unattended() {
    local label
    label=$(blkid -o value -s LABEL -- "$iso")
    timeout --foreground "$install_timeout" "${machine[@]}" \
        -cdrom "$iso" \
        -kernel "$work/vmlinuz-linux-cachyos" -initrd "$work/initramfs-linux-cachyos.img" \
        -append "archisobasedir=crownos archisolabel=$label console=ttyS0" \
        -fw_cfg "name=opt/org.crownos/autoinstall,file=$autoinstall" \
        -serial "file:$work/install.log" ||
        die "the install VM did not power off within ${install_timeout}s; see $work/install.log"
    grep -q 'crownos-installer: install complete' "$work/install.log" ||
        die "the install failed; see $work/install.log"
}

# The installer ends by printing the boot and update setup from inside the new
# system (grep -H, systemctl is-enabled, btrfs subvolume get-default, ls of
# EFI/CrownOS and EFI/refind). Only that output is matched: the logged commands
# never carry the path:content shape, and their file names follow a slash
# rather than the start of a line or a space.
assert_installed_layout() {
    local log=$work/install.log expected
    local -a layout=(
        '/efi/EFI/refind/refind.conf:timeout -1'
        '/efi/EFI/refind/refind.conf:default_selection "CrownOS"'
        '/efi/EFI/refind/refind.conf:include crownos-rollback.conf'
        '/etc/mkinitcpio.conf.d/crownos.conf:HOOKS=.*block crownos-recover filesystems .*'
        '/etc/snapper/configs/root:NUMBER_LIMIT="10"'
        '/etc/pacman.conf:Server = https://repo.crownos.org/(v[0-9.]+|testing)/[$]arch'
        'crownos-recover-finish.service enabled'
        'crownos-updated.service enabled'
        'path @'
        'vmlinuz-linux-cachyos'
        'initramfs-linux-cachyos.img'
        'refind_x64.efi'
        'rollback'
    )
    for expected in "${layout[@]}"; do
        grep -qE "(^|[[:space:]])${expected}[[:space:]]*$" "$log" ||
            die "the installed system lacks \`$expected\`; see $log"
    done
}

# The installer logs the files it writes as heredocs, so the log shows the
# setup state of the installed system without a read of the disk image.
assert_setup_recorded() {
    local log=$work/install.log expected
    local -a recorded=(
        'cat > [^ ]*/etc/crownos/setup\.ron'
        '(^|[[:space:]])browser: Brave,'
        '(^|[[:space:]])developer_tools: \(claude_code: false, codex: true, cursor: false\),'
        'arch-chroot [^ ]+ systemctl enable .*crownos-setup\.service'
    )
    for expected in "${recorded[@]}"; do
        grep -qaE "$expected" "$log" || die "the install log lacks \`$expected\`; see $log"
    done
}

assert_booted_layout() {
    local log=$work/boot.log
    grep -q 'running hook \[crownos-recover\]' "$log" ||
        die "the installed initramfs did not run crownos-recover; see $log"
    # rEFInd prints the options it hands the kernel as "Using load options";
    # the kernel's own "Command line:" line stays in its log buffer on this path.
    local command_line
    command_line=$(grep -aE "Command line:|Using load options '" "$log") ||
        die "neither rEFInd nor the installed kernel printed the command line; see $log"
    if grep -qE 'crownos\.recover|subvol(id)?=' <<<"$command_line"; then
        die "the default boot entry names recovery or a subvolume; see $log"
    fi
    grep -q 'root=PARTUUID=' <<<"$command_line" ||
        die "the default boot entry does not name the root by PARTUUID; see $log"
    grep -qaE 'Started .*(crownos-setup\.service|CrownOS post-install setup)' "$log" ||
        die "the installed system did not start crownos-setup.service; see $log"
}

assert_android_recorded() {
    local log=$work/install.log expected
    local -a recorded=(
        'pacstrap .*[[:space:]]waydroid[[:space:]]'
        'pacstrap .*[[:space:]]crownos-android([[:space:]]|$)'
        'cat > [^ ]*/etc/crownos/android\.ron'
        '(^|[[:space:]])google_play: true,'
        'touch [^ ]*/var/lib/crownos/android/pending'
        'arch-chroot [^ ]+ systemctl enable crownos-android-setup\.service'
        'arch-chroot [^ ]+ systemctl --global enable crown-androidd\.socket'
    )
    for expected in "${recorded[@]}"; do
        grep -qaE "$expected" "$log" || die "the install log lacks \`$expected\`; see $log"
    done
}

# Succeeds when LOG has a line that matches PATTERN; fails when the VM stops or TIMEOUT seconds pass first.
await_line() {
    local log=$1 pattern=$2 timeout=$3 vm=$4 waited
    for ((waited = 0; waited < timeout; waited += 5)); do
        grep -qaE -- "$pattern" "$log" 2>/dev/null && return 0
        kill -0 "$vm" 2>/dev/null || return 1
        sleep 5
    done
    return 1
}

await_exit() {
    local vm=$1 timeout=$2 waited
    for ((waited = 0; waited < timeout; waited += 5)); do
        kill -0 "$vm" 2>/dev/null || return 0
        sleep 5
    done
    return 1
}

stop_vm_and_die() {
    kill "$1" 2>/dev/null || true
    die "$2"
}

boot_installed() {
    local log=$work/boot.log vm
    "${machine[@]}" -serial "file:$log" &
    vm=$!
    await_line "$log" "$booted" "$boot_timeout" "$vm" ||
        stop_vm_and_die "$vm" "the installed system did not boot within ${boot_timeout}s; see $log"
    kill "$vm"
    assert_booted_layout
}

# QEMU and this script open the monitor FIFOs read-write, so neither side blocks on them.
boot_until_android_setup_waits() {
    local log=$work/boot.log vm monitor
    mkfifo -- "$work/monitor.in" "$work/monitor.out"
    "${machine[@]}" -serial "file:$log" -monitor "pipe:$work/monitor" &
    vm=$!
    exec {monitor}<>"$work/monitor.in"
    await_line "$log" "$booted" "$boot_timeout" "$vm" ||
        stop_vm_and_die "$vm" "the installed system did not boot within ${boot_timeout}s; see $log"
    await_line "$log" 'Started .*Set up Android apps' "$boot_timeout" "$vm" ||
        stop_vm_and_die "$vm" "crownos-android-setup.service did not start; see $log"
    sleep "$setup_settle"
    printf 'system_powerdown\n' >&"$monitor"
    await_exit "$vm" "$shutdown_timeout" ||
        stop_vm_and_die "$vm" "the installed system did not power off within ${shutdown_timeout}s; see $log"
    exec {monitor}>&-
    grep -q 'reboot: Power down' "$log" || die "the installed system did not shut down cleanly; see $log"
    assert_booted_layout
}

# `btrfs restore` reads a filesystem image but takes no offset, so the root
# partition is copied out of the disk first. Only the paths the checks read are restored.
restore_android_state() {
    local start sectors type
    while read -r start sectors type; do
        [[ $type == "$root_partition_type" ]] || continue
        dd if="$work/disk.raw" of="$work/root.img" bs=1M iflag=skip_bytes,count_bytes \
            skip=$((start * 512)) count=$((sectors * 512)) conv=sparse status=none
        mkdir -p -- "$work/restored"
        btrfs restore -S --path-regex '^/(|@(|/etc(|/systemd(|/user(|/.*)))|/var(|/lib(|/crownos(|/android(|/.*))))))$' \
            "$work/root.img" "$work/restored" >/dev/null ||
            die "btrfs restore could not read the installed root"
        rm -f -- "$work/root.img"
        return
    done < <(partx -g -o START,SECTORS,TYPE -- "$work/disk.raw")
    die "the installed disk has no root partition"
}

assert_android_state() {
    local installed=$work/restored/@
    local status=$installed/var/lib/crownos/android/setup.json
    [[ -L $installed/etc/systemd/user/sockets.target.wants/crown-androidd.socket ]] ||
        die "crown-androidd.socket is not enabled for every user"
    [[ -L $installed/etc/systemd/user/paths.target.wants/crown-androidd.path ]] ||
        die "crown-androidd.path is not enabled for every user"
    [[ -e $installed/var/lib/crownos/android/pending ]] ||
        die "the Android setup pending marker is gone, but setup cannot finish without a network"
    grep -qE '"stage":[[:space:]]*"waiting_for_network"' "$status" 2>/dev/null ||
        die "setup.json does not report waiting_for_network: $(cat -- "$status" 2>/dev/null || echo 'no setup.json')"
}

prepare_disk
extract_live_kernel
printf 'installing %s\n' "${iso##*/}"
install_unattended
assert_installed_layout
assert_setup_recorded
if [[ -n $android ]]; then
    assert_android_recorded
    printf 'booting the installed system until Android setup waits for the network\n'
    boot_until_android_setup_waits
    restore_android_state
    assert_android_state
    printf 'pass: %s installs offline with Android apps and starts their setup\n' "${iso##*/}"
else
    printf 'booting the installed system\n'
    boot_installed
    printf 'pass: %s installs offline and boots\n' "${iso##*/}"
fi
