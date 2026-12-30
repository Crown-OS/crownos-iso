# shellcheck shell=bash disable=SC2154
# Shared by the scripts in this directory. Source it after setting `root`.

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

newest_iso() {
    local iso newest=''
    for iso in "$root"/out/*.iso; do
        [[ $iso -nt $newest ]] && newest=$iso
    done
    printf '%s' "$newest"
}

require_tools() {
    local tool missing=()
    for tool; do
        command -v -- "$tool" >/dev/null || missing+=("$tool")
    done
    ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]} (see docs/publishing.md)"
}

readonly platforms=(x86_64 arm64 snapdragon apple-silicon mac-intel)

platform_architecture() {
    case $1 in
        x86_64 | mac-intel) echo x86_64 ;;
        arm64 | snapdragon | apple-silicon) echo aarch64 ;;
        *) die "CROWNOS_PLATFORM is one of ${platforms[*]}, not '$1'" ;;
    esac
}

# The platform that the scripts work for, and its native architecture.
crownos_platform=${CROWNOS_PLATFORM:-x86_64}
crownos_architecture=$(platform_architecture "$crownos_platform") || exit 1

toml() { python3 -I "$root/scripts/toml.py" "$@"; }

manifest_json() {
    [[ -n ${manifest_cache:-} ]] || manifest_cache=$(toml json "$root/components.toml")
    printf '%s\n' "$manifest_cache"
}

# The entries of components.toml that belong to $crownos_platform, as a JSON
# array. `asset` and `sha256` are those of its architecture. An entry without a
# release for that architecture has neither and gets `unpinned = true`.
platform_packages() {
    manifest_json | jq -c --arg platform "$crownos_platform" --arg architecture "$crownos_architecture" '
        def fits_architecture: (.asset // "") | endswith("-\($architecture).pkg.tar.zst") or endswith("-any.pkg.tar.zst");
        [.package[]
         | select(.platforms == null or (.platforms | index($platform)))
         | if has("source") or fits_architecture then .
           elif has($architecture) then . + .[$architecture]
           else del(.asset, .sha256) + {unpinned: true} end
         | del(.aarch64)]'
}

# vX.Y.Z on a tag, else X.Y.Z.rN.gSHA: above the last tag, below the next.
iso_version() {
    if [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
        printf '%s\n' "${GITHUB_REF_NAME#v}"
        return
    fi
    local exact described
    if exact=$(git -C "$root" describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null); then
        printf '%s\n' "${exact#v}"
        return
    fi
    described=$(git -C "$root" describe --tags --long --match 'v[0-9]*') ||
        die "no v* tag reachable from HEAD; fetch tags (fetch-depth: 0)"
    local commit=${described##*-g} rest=${described%-g*}
    local distance=${rest##*-} tag=${rest%-*}
    printf '%s.r%s.g%s\n' "${tag#v}" "$distance" "$commit"
}

build_id() { git -C "$root" rev-parse HEAD; }

# Every release an installed system steps through up to VERSION, oldest first.
release_chain() {
    local version=$1 tag last=''
    require_tools vercmp
    while read -r tag; do
        (($(vercmp "${tag#v}" "$version") <= 0)) || continue
        last=${tag#v}
        printf '%s\n' "$last"
    done < <(git -C "$root" tag --list 'v[0-9]*' --sort=version:refname)
    [[ $last == "$version" ]] || printf '%s\n' "$version"
}

release_restart() {
    local version=$1 channel=$2 file=$root/releases/$1/release.toml restart
    if [[ ! -e $file ]]; then
        [[ $channel == testing ]] || die "releases/$version/release.toml is missing; a stable release needs it (releases/README.md)"
        echo reboot
        return
    fi
    restart=$(toml json "$file" | jq -r '.restart // empty') || die "cannot read releases/$version/release.toml"
    [[ $restart == @(session|soft-reboot|reboot) ]] ||
        die "releases/$version/release.toml: restart is session, soft-reboot or reboot, not '$restart'"
    printf '%s\n' "$restart"
}

# The packages that releases/VERSION/release.toml retires, as a JSON array.
# A testing build between two tags has no release.toml and retires nothing.
release_retired() {
    local version=$1 file=$root/releases/$1/release.toml retired
    [[ -e $file ]] || { echo '[]'; return; }
    retired=$(toml json "$file" | jq -c '.retired // []') || die "cannot read releases/$version/release.toml"
    jq -e 'type == "array" and all(.[]; type == "string" and test("^[A-Za-z0-9][A-Za-z0-9@._+-]{0,127}$"))' \
        <<<"$retired" >/dev/null || die "releases/$version/release.toml: retired is a list of package names, not $retired"
    printf '%s\n' "$retired"
}

default_channel() {
    if git -C "$root" describe --tags --exact-match --match 'v[0-9]*' >/dev/null 2>&1; then
        echo stable
    else
        echo testing
    fi
}

package_name() {
    local asset=${1##*/}
    printf '%s\n' "${asset%-*-*-*}"
}

package_file_architecture() {
    local stem=${1%.pkg.tar.zst}
    printf '%s\n' "${stem##*-}"
}

package_field() {
    local info key value
    info=$(bsdtar -qxOf "$1" .PKGINFO)
    while IFS=' = ' read -r key value; do
        if [[ $key == "$2" ]]; then printf '%s\n' "$value"; fi
    done <<<"$info"
}

package_version() { package_field "$1" pkgver; }

# Checkout directories the component workspaces expect under another name.
declare -grA sibling_repo_of_dir=([llts-protocol]=lls-protocol)

sibling_dir() {
    local dir
    for dir in "${!sibling_repo_of_dir[@]}"; do
        [[ ${sibling_repo_of_dir[$dir]} == "$1" ]] && { printf '%s\n' "$dir"; return; }
    done
    printf '%s\n' "$1"
}

sibling_repo() { printf '%s\n' "${sibling_repo_of_dir[$1]:-$1}"; }
