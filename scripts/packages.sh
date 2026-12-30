#!/usr/bin/env bash
# Reads the third-party package lists in packages/. packages/<name>.list is for
# each platform, and packages/platforms/<platform>/<name>.list adds the names of
# one platform. On a platform each name is in one list, and the list says where
# the package goes (see the header of each file).
#
#   packages.sh names live|mirror|install-base
#                                   the names the live image or the offline mirror needs,
#                                   besides the packages of components.toml; install-base
#                                   is what crownos-installer pacstraps besides them
#   packages.sh check               refuses a name in two lists, or a CrownOS package
#                                   that components.toml already names, on any platform
#
# CROWNOS_PLATFORM selects the platform of names (default: x86_64).

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

lists=$root/packages
every_list=(desktop platform system live mirror drivers android)

list_files() {
    local platform=$1 list file
    for list in "${@:2}"; do
        for file in "$lists/$list.list" "$lists/platforms/$platform/$list.list"; do
            [[ ! -e $file ]] || printf '%s\n' "$file"
        done
    done
}

names_in() {
    local -a files
    mapfile -t files < <(list_files "$crownos_platform" "$@")
    cat -- "${files[@]}" | sed -E '/^[[:space:]]*(#|$)/d'
}

check() {
    local repeated listed_components
    for crownos_platform in "${platforms[@]}"; do
        [[ -e $lists/platforms/$crownos_platform/platform.list ]] ||
            die "packages/platforms/$crownos_platform/platform.list is missing"
        repeated=$(names_in "${every_list[@]}" | sort | uniq -d)
        [[ -z $repeated ]] || die "packages/ names these in more than one list of $crownos_platform:"$'\n'"$repeated"
        listed_components=$(comm -12 <(names_in "${every_list[@]}" | sort) \
            <(manifest_json | jq -r '.package[].name' | sort))
        [[ -z $listed_components ]] || die "packages/ names these components.toml packages:"$'\n'"$listed_components"
    done
}

case ${1:-} in
    names)
        case ${2:-} in
            live) names_in system live ;;
            mirror) names_in system mirror drivers android ;;
            install-base) names_in system mirror ;;
            *) die "usage: packages.sh names live|mirror|install-base" ;;
        esac
        ;;
    check) check ;;
    *) die "usage: packages.sh names live|mirror|install-base | check" ;;
esac
