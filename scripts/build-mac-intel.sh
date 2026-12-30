#!/usr/bin/env bash
# Builds the live media for Intel Macs without the T2 chip. It is the x86-64
# image of build.sh with the files of crownos-mac-intel: the approved models and
# the rules that keep the macOS partitions read-only.
#
#   CROWNOS_PLATFORM=mac-intel build-mac-intel.sh [--repo DIR] [--include-candidates]
#                      [--siblings DIR] [--squashfs-level LEVEL] [--stage-only]
#
#   --repo        the repository that `manifest.sh resolve` wrote
#                 [default: target/repo-mac-intel; the script resolves it when it has no database]
#   --include-candidates  also approve the models that have no recorded hardware
#                 test. A testing image always does. A stable image needs this
#                 option when it is built to be tested
#   --siblings    the directory of the crownos-mac-intel and crownos-icon-theme
#                 checkouts [default: the directory above this repository]
#   --squashfs-level  the zstd level of the live image, 1 to 22 [default: 19]
#   --stage-only  prepare target/mac-intel and stop before the image build
#
# Output: out/crownos-VERSION-mac-intel.iso. A Mac starts it from a USB drive,
# so there are no payload files for the Migration Assistant.
#
# The build works in target/mac-intel, a copy of this repository, so it does not
# change profile/. As in build.sh, mkarchiso asks sudo for root.

set -euo pipefail
shopt -s nullglob

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export CROWNOS_PLATFORM=${CROWNOS_PLATFORM:-mac-intel}
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

target=$root/target
stage=$target/mac-intel
repo_dir='' include_candidates=false siblings=$root/.. squashfs_level=19 stage_only=false
while (($#)); do
    case $1 in
        --repo) repo_dir=$(realpath -- "${2:?--repo needs a directory}"); shift 2 ;;
        --include-candidates) include_candidates=true; shift ;;
        --siblings) siblings=${2:?--siblings needs a directory}; shift 2 ;;
        --squashfs-level) squashfs_level=${2:?--squashfs-level needs a level}; shift 2 ;;
        --stage-only) stage_only=true; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [[ ! $squashfs_level =~ ^[0-9]+$ ]] || ((squashfs_level < 1 || squashfs_level > 22)); then
    die "--squashfs-level must be 1 to 22, not $squashfs_level"
fi
[[ $crownos_platform == mac-intel ]] || die "set CROWNOS_PLATFORM to mac-intel, not $crownos_platform"
siblings=$(realpath -- "$siblings")
mac=$siblings/crownos-mac-intel
[[ -x $mac/scripts/mac-media ]] || die "no crownos-mac-intel checkout in $siblings"
channel=$(default_channel)
if $include_candidates; then channel=testing; fi

resolve_repository() {
    if [[ -z $repo_dir ]]; then
        repo_dir=$target/repo-mac-intel
        [[ -e $repo_dir/crownos.db ]] ||
            "$root/scripts/manifest.sh" resolve "$repo_dir" --icon-theme "$siblings/crownos-icon-theme" --siblings "$siblings"
    fi
    [[ -e $repo_dir/crownos.db ]] || die "$repo_dir is not a resolved repository"
}

# target/ stays, because build.sh keeps its package cache there.
stage_repository() {
    local path
    mkdir -p -- "$stage"
    find "$stage" -mindepth 1 -maxdepth 1 ! -name target -exec rm -rf -- {} +
    while IFS= read -r -d '' path; do
        [[ -e $root/$path || -L $root/$path ]] || continue
        mkdir -p -- "$stage/$(dirname -- "$path")"
        cp -d --preserve=mode,timestamps -- "$root/$path" "$stage/$path"
    done < <(git -C "$root" ls-files -z --cached --others --exclude-standard)
    printf 'gitdir: %s\n' "$(git -C "$root" rev-parse --absolute-git-dir)" >"$stage/.git"
}

stage_mac_files() {
    local identity=$stage/profile/airootfs/usr/lib/crownos
    cp -dR --preserve=mode -- "$mac/airootfs/." "$stage/profile/airootfs/"
    mkdir -p -- "$identity"
    printf '%s\n' "$models" >"$identity/models"
}

# Reads a file of the live root out of the finished image.
live_file() {
    local image=$1 path=$2 block
    block=$(xorriso -indev "$image" -find /crownos/x86_64/airootfs.sfs -exec report_lba 2>/dev/null |
        awk -F, '/^File data lba:/ { print $2 + 0 }')
    [[ -n $block ]] || die "$image has no live root"
    unsquashfs -offset $((block * 2048)) -cat "$image" "$path"
}

check_image() {
    local image=$1 rules=etc/udev/rules.d/70-crownos-mac-storage.rules
    [[ $(live_file "$image" usr/lib/crownos/platform) == mac-intel ]] || die "the image is for another platform"
    [[ $(live_file "$image" usr/lib/crownos/models) == "$models" ]] || die "the image does not hold the approved models"
    [[ $(live_file "$image" "$rules") == "$(<"$mac/airootfs/$rules")" ]] || die "the image does not protect macOS"
}

"$mac/scripts/mac-media" check
models=$("$mac/scripts/mac-media" models --channel "$channel")
$stage_only || require_tools mkarchiso unsquashfs xorriso
stage_repository
stage_mac_files
if $stage_only; then
    printf 'stage: %s\n' "$stage"
    exit
fi

resolve_repository
rm -rf -- "$stage/out"
"$stage/scripts/build.sh" --repo "$repo_dir" --icon-theme "$siblings/crownos-icon-theme" --squashfs-level "$squashfs_level"
built=("$stage"/out/*.iso)
((${#built[@]} == 1)) || die "expected one image in $stage/out"
check_image "${built[0]}"
version=$(live_file "${built[0]}" usr/share/crownos/manifest.toml >"$target/mac-intel-manifest.toml" &&
    toml json "$target/mac-intel-manifest.toml" | jq -er .version)
image=$root/out/crownos-$version-mac-intel.iso
mkdir -p -- "$root/out"
mv -- "${built[0]}" "$image"
printf 'image: %s\n' "$image"
