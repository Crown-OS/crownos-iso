#!/usr/bin/env bash
# Builds the live media for ARM64 UEFI computers. CROWNOS_PLATFORM selects them:
#
#   arm64        computers whose firmware describes the hardware (crownos-arm)
#   snapdragon   the boards in media.toml of crownos-snapdragon
#
#   build-arm-image.sh [--repo DIR] [--channel testing|stable] [--include-candidates]
#                      [--mirror URL] [--cache DIR] [--siblings DIR] [--compression xz|lz4]
#
#   --repo        the repository that `manifest.sh resolve` wrote
#                 [default: target/repo-PLATFORM; the script resolves it when it has no database]
#   --channel     the channel in the manifest of the image [default: stable on a v* tag, else testing]
#   --include-candidates  also approve the computers that have no recorded hardware
#                 test. A testing image always does. A stable image needs this
#                 option when it is built to be tested
#   --mirror      the Arch Linux ARM mirror [default: http://mirror.archlinuxarm.org]
#   --cache       the downloads that media.lock pins [default: target/arm-packages]
#   --siblings    the directory of the crownos-arm, crownos-snapdragon and
#                 crownos-icon-theme checkouts [default: the directory above this repository]
#   --compression  the compression of the live image [default: xz]. lz4 builds much
#                 faster and makes a larger image. The kernel of Arch Linux ARM
#                 cannot read the zstd compression of the x86-64 image
#
# Output, replaced on each build:
#   out/crownos-VERSION-PLATFORM.iso    the image to write to a USB drive
#   target/payload-PLATFORM/            the same files, for the Migration Assistant:
#     crownos/boot/aarch64/crownos.efi  the unified kernel image
#     crownos/aarch64/airootfs.sfs      the live root, with airootfs.sha512
#     crownos/aarch64/{platform,models,windows-models,cmdline,manifest.toml}
#
# The build needs no root and changes nothing outside this directory. The
# requirements are in docs/media.md of crownos-arm.

set -euo pipefail
shopt -s nullglob

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

target=$root/target
profile=$root/profile
repo_dir='' channel='' include_candidates=false mirror=http://mirror.archlinuxarm.org
cache=$target/arm-packages siblings=$root/.. compression=xz
while (($#)); do
    case $1 in
        --repo) repo_dir=$(realpath -- "${2:?--repo needs a directory}"); shift 2 ;;
        --channel) channel=${2:?--channel needs testing or stable}; shift 2 ;;
        --include-candidates) include_candidates=true; shift ;;
        --mirror) mirror=${2:?--mirror needs a URL}; shift 2 ;;
        --cache) cache=${2:?--cache needs a directory}; shift 2 ;;
        --siblings) siblings=${2:?--siblings needs a directory}; shift 2 ;;
        --compression) compression=${2:?--compression needs xz or lz4}; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ $compression == @(xz|lz4) ]] || die "--compression is xz or lz4, not $compression"
[[ $crownos_platform == @(arm64|snapdragon) ]] || die "set CROWNOS_PLATFORM to arm64 or snapdragon, not $crownos_platform"
channel=${channel:-$(default_channel)}
[[ $channel == @(testing|stable) ]] || die "the channel is testing or stable, not $channel"
approval=$channel
if $include_candidates; then approval=testing; fi

siblings=$(realpath -- "$siblings")
arm=$siblings/crownos-arm
platform_directory=$arm
if [[ $crownos_platform == snapdragon ]]; then platform_directory=$siblings/crownos-snapdragon; fi
[[ -x $arm/scripts/arm-media && -e $platform_directory/media.toml ]] ||
    die "$siblings needs the checkouts crownos-arm and ${platform_directory##*/}"
require_tools bsdtar fakeroot git gpg gpgv jq mcopy mkfs.fat mksquashfs mmd pacman python3 repo-add unshare vercmp xorriso

arm_media() { "$arm/scripts/arm-media" "$platform_directory" "$@"; }

stage=$target/arm-image-$crownos_platform
overlay=$stage/overlay
payload=$target/payload-$crownos_platform
pinned=$target/arm-pinned-$crownos_platform
offline_cache=$target/arm-offline-$crownos_platform
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(date +%s)}
iso_uuid=$(date --utc --date="@$SOURCE_DATE_EPOCH" +%F-%H-%M-%S-00)

# A build that stopped leaves a live root whose files belong to other users of
# the namespace of build-root.
remove_stage() {
    local -a as_builder=()
    ((EUID == 0)) || as_builder=(unshare --user --map-auto --map-root-user)
    "${as_builder[@]}" rm -rf -- "$stage"
}

resolve_repository() {
    if [[ -z $repo_dir ]]; then
        repo_dir=$target/repo-$crownos_platform
        [[ -e $repo_dir/crownos.db ]] ||
            "$root/scripts/manifest.sh" resolve "$repo_dir" --icon-theme "$siblings/crownos-icon-theme" --siblings "$siblings"
    fi
    [[ -e $repo_dir/crownos.db ]] || die "$repo_dir is not a resolved repository"
}

# Only the files that media.lock names go into the repository that pacman sees.
pin_packages() {
    local lock_hash files
    lock_hash=$(sha256sum <"$platform_directory/media.lock")
    files=$(arm_media fetch --mirror "$mirror" "$platform_directory/media.lock" "$cache")
    [[ ! -e $pinned/lock.sha256 || $(<"$pinned/lock.sha256") != "$lock_hash" ]] || return 0
    rm -rf -- "$pinned"
    mkdir -p -- "$pinned"
    mapfile -t files <<<"$files"
    cp --link -- "${files[@]}" "$pinned/" 2>/dev/null || cp -- "${files[@]}" "$pinned/"
    repo-add --quiet "$pinned/pinned.db.tar.zst" "${files[@]/#*\//$pinned/}"
    printf '%s\n' "$lock_hash" >"$pinned/lock.sha256"
}

# The live root needs no kernel image on an EFI partition, so the hooks that
# build one do not run.
write_pacman_conf() {
    local hook
    mkdir -p -- "$stage/hooks"
    for hook in 90-mkinitcpio-install.hook "$root"/packaging/boot/systemd-boot/hooks/*.hook; do
        ln -s /dev/null "$stage/hooks/${hook##*/}"
    done
    cat >"$stage/pacman.conf" <<CONF
[options]
Architecture = aarch64
HookDir = $stage/hooks/
SigLevel = Never
DisableSandbox

[pinned]
Server = file://$pinned

[crownos]
Server = file://$repo_dir
CONF
}

write_package_lists() {
    {
        "$root/scripts/packages.sh" names live
        "$root/scripts/manifest.sh" names live
        arm_media packages
    } | sort -u >"$stage/live.packages"
    {
        "$root/scripts/packages.sh" names mirror
        "$root/scripts/manifest.sh" names system
        "$root/scripts/manifest.sh" names offline
        arm_media packages
    } | sort -u >"$stage/install.packages"
}

# Only the tracked files, because build.sh stages x86-64 files beside them.
stage_profile() {
    local path
    while IFS= read -r -d '' path; do
        mkdir -p -- "$overlay/$(dirname -- "$path")"
        cp -d --preserve=mode -- "$profile/airootfs/$path" "$overlay/$path"
    done < <(git -C "$profile/airootfs" ls-files -z .)
    rm -f -- "$overlay/etc/mkinitcpio.d/linux.preset"
    install -Dm644 -- "$arm/config/pacman.conf" "$overlay/etc/pacman.conf"
    install -Dm644 -t "$overlay/etc/pacman.d" "$arm/config/mirrorlist" "$arm/config/crownos-offline.conf"
    install -Dm644 -t "$overlay/etc/crownos/defaults" "$root"/defaults/live/*.ron
    mkdir -p -- "$overlay/home/crownos-live/.config/crownos"
}

stage_identity() {
    local shared=$overlay/usr/share/crownos identity=$overlay/usr/lib/crownos keyring_home
    mkdir -p -- "$shared" "$identity"
    "$root/scripts/manifest.sh" published "$channel" "$repo_dir" >"$shared/manifest.toml"
    {
        "$root/scripts/packages.sh" names install-base
        arm_media packages
    } | sort -u >"$shared/install-base.packages"
    keyring_home=$(mktemp -d)
    gpg --homedir "$keyring_home" --batch --quiet --import "$root/packaging/crownos-keyring/crownos.gpg"
    gpg --homedir "$keyring_home" --batch --armor --export >"$shared/crownos-archive-keyring.asc"
    rm -rf -- "$keyring_home"
    printf '%s\n' "$models" >"$identity/models"
    arm_media arguments >"$identity/kernel-arguments"
}

# The profile names the modules and the microcode hook of x86-64.
stage_initramfs() {
    sed -i -E -e "s/^MODULES=.*/MODULES=($(arm_media modules))/" -e 's/ microcode / /' \
        "$overlay/etc/mkinitcpio.conf.d/archiso.conf"
}

write_kernel_arguments() {
    local options
    options=$(sed -n 's/^options[[:space:]]*//p' "$profile/efiboot/loader/entries/01-crownos.conf")
    options=${options//%INSTALL_DIR%/crownos}
    options=${options//%ARCHISO_UUID%/$iso_uuid}
    printf '%s %s\n' "$options" "$(arm_media arguments)" | sed 's/ *$//' >"$stage/cmdline"

    local tree
    local -a trees
    mapfile -t trees < <(arm_media device-trees --channel "$approval")
    : >"$stage/uki.arguments"
    ((${#trees[@]})) || return 0
    printf -- '--hwids=/usr/lib/systemd/boot/hwids/aa64\n' >>"$stage/uki.arguments"
    for tree in "${trees[@]}"; do
        printf -- '--devicetree-auto=/boot/dtbs/%s\n' "$tree" >>"$stage/uki.arguments"
    done
}

write_image_options() {
    local -A file_permissions
    local -a airootfs_image_tool_options
    local path user group mode
    # shellcheck source=profile/profiledef.sh
    source "$profile/profiledef.sh"
    [[ ${airootfs_image_tool_options[*]:0:3} == '-comp zstd -Xcompression-level' ]] ||
        die "profile/profiledef.sh has other compression options than this script expects"
    printf '%s\n' -comp "$compression" "${airootfs_image_tool_options[@]:4}" >"$stage/squashfs.arguments"
    for path in "${!file_permissions[@]}"; do
        IFS=: read -r user group mode <<<"${file_permissions[$path]}"
        printf '%s %s %s %s\n' "$mode" "$user" "$group" "$path"
    done | sort -k4 >"$stage/permissions"
}

write_audit() {
    {
        printf '%s\n' '#!/usr/bin/env bash'
        printf "exec %q %q audit --channel %q \"\$1\"\n" \
            "$arm/scripts/arm-media" "$platform_directory" "$approval"
    } >"$stage/audit"
    chmod +x "$stage/audit"
}

collect_payload() {
    local live=$payload/crownos/aarch64
    rm -rf -- "$payload"
    install -Dm644 -- "$stage/crownos.efi" "$payload/crownos/boot/aarch64/crownos.efi"
    mkdir -p -- "$live"
    mv -- "$stage/airootfs.sfs" "$live/airootfs.sfs"
    (cd -- "$live" && sha512sum airootfs.sfs >airootfs.sha512)
    printf '%s\n' "$crownos_platform" >"$live/platform"
    cp -- "$overlay/usr/lib/crownos/models" "$live/models"
    arm_media windows-models --channel "$approval" >"$live/windows-models"
    cp -- "$overlay/usr/lib/crownos/kernel-arguments" "$live/cmdline"
    cp -- "$overlay/usr/share/crownos/manifest.toml" "$live/manifest.toml"
    chmod -R u=rwX,go=rX -- "$payload"
}

# systemd-boot reads files only from its own partition, so the unified kernel
# image is on the EFI partition of the image and also in the ISO 9660 tree. The
# tree starts too when a user copies it to a FAT32 drive.
write_iso() {
    local version=$1 image=$2 tree=$stage/iso esp=$stage/efiboot.img size_kib
    local -a fat32=()
    mkdir -p -- "$tree"/{EFI/BOOT,boot,loader/entries}
    cp -R --link -- "$payload/crownos" "$tree/"
    cp -- "$stage/systemd-boot.efi" "$tree/EFI/BOOT/BOOTAA64.EFI"
    cp -- "$profile/efiboot/loader/loader.conf" "$tree/loader/loader.conf"
    printf 'title    CrownOS\nsort-key 01\nefi      /crownos/boot/aarch64/crownos.efi\n' >"$tree/loader/entries/01-crownos.conf"
    : >"$tree/boot/$iso_uuid.uuid"

    size_kib=$(($(du -sk --apparent-size -- "$tree/EFI" "$tree/loader" "$tree/crownos/boot" | awk '{ sum += $1 } END { print sum }') + 8192))
    ((size_kib < 36864)) || fat32=(-F 32)
    rm -f -- "$esp"
    mkfs.fat -C -n ARCHISO_EFI "${fat32[@]}" "$esp" "$size_kib" >/dev/null
    mmd -i "$esp" ::/crownos ::/crownos/boot
    mcopy -s -i "$esp" "$tree/EFI" "$tree/loader" ::/
    mcopy -s -i "$esp" "$tree/crownos/boot/aarch64" ::/crownos/boot/

    mkdir -p -- "$root/out"
    rm -f -- "$image"
    xorriso -no_rc -as mkisofs -iso-level 3 -full-iso9660-filenames -joliet -joliet-long -rational-rock \
        -volid "CROWNOS_$(date --utc --date="@$SOURCE_DATE_EPOCH" +%Y%m)" -appid 'CrownOS Installer' \
        -publisher 'CrownOS <https://crownos.org>' -preparer "crownos $version" \
        -partition_offset 16 -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$esp" -appended_part_as_gpt \
        -eltorito-alt-boot -e --interval:appended_partition_2:all:: -no-emul-boot \
        -eltorito-catalog EFI/boot.cat -no-pad -output "$image" "$tree"
}

arm_media check
models=$(arm_media models --channel "$approval")
"$root/scripts/manifest.sh" names all >/dev/null
remove_stage
mkdir -p -- "$overlay"
resolve_repository
pin_packages
write_pacman_conf
write_package_lists
stage_profile
stage_identity
stage_initramfs
write_kernel_arguments
write_image_options
write_audit
"$root/scripts/mirror.sh" "$stage/pacman.conf" "$offline_cache" "$overlay/var/cache/crownos/mirror" "$stage/install.packages"
"$arm/scripts/build-root" "$stage"
collect_payload
arm_media verify --channel "$approval" "$payload"
version=$(toml json "$payload/crownos/aarch64/manifest.toml" | jq -er .version)
image=$root/out/crownos-$version-$crownos_platform.iso
write_iso "$version" "$image"
remove_stage
printf 'image: %s\npayload: %s\n' "$image" "$payload"
