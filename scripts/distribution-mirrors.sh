#!/usr/bin/env bash
# Input files have already passed the catalog gate. No release input is executed.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"
# shellcheck source=scripts/repo.sh
source "$root/scripts/repo.sh"

cd "${1:?usage: distribution-mirrors.sh DIRECTORY}"
: "${SSH_KEY:?}" "${SOURCEFORGE_USER:?}" "${SIGNING_KEY:?}"
image=$(jq -er .image release.json)
version=$(jq -er .version release.json)
tag=installers-$crownos_platform-v$version
mapfile -t assistants < <(jq -er '.assistants[]' release.json)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && ${#assistants[@]} -gt 0 ]] || die "invalid release"
for name in "$image" "${assistants[@]}"; do
    [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]+$ && -f $name && ! -L $name && ! -e $name.sig && ! -e $name.sha256 ]] ||
        die "invalid artifact $name"
done
mirror_files=("$image" "$image.sig" "$image.sha256")
while IFS= read -r relative; do
    [[ $relative =~ ^crownos/(boot/)?(x86_64|aarch64)/[a-z][a-z0-9.-]+$ &&
        -f payload/$relative && $(realpath -- "payload/$relative") == "$PWD/payload/$relative" ]] ||
        die "invalid payload file $relative"
    mirror_files+=("payload/$relative")
done < <(jq -r '.payload[].path' release.json)

scratch=$(mktemp -d)
trap 'gpgconf --kill gpg-agent; rm -rf -- "$scratch"' EXIT
export GNUPGHOME="$scratch"
printf '%s\n' "$SIGNING_KEY" | gpg --batch --import
CROWNOS_SIGNING_KEY=$(gpg --list-secret-keys --with-colons | awk -F: '/^fpr:/ { print $10; exit }')
export CROWNOS_SIGNING_KEY
if ! release_exists "$tag"; then
    gh release create "$tag" --repo "$release_repo" --latest=false --target "$(git rev-parse "v$version^{commit}")" --title "$tag" \
        --notes "Assistant mirrors. Check model support, signatures and release status at https://crownos.org/download."
fi
index=$(asset_index "$tag")
# Preserve the original detached signature on a retry. GnuPG signs a timestamp.
for file in "$image" "${assistants[@]}"; do
    if [[ -n $(asset_field "$index" "$file.sig" 2) ]]; then
        gh release download "$tag" --repo "$release_repo" --pattern "$file.sig"
        gpg --batch --no-auto-key-retrieve --verify "$file.sig" "$file"
        sha256sum -- "$file" >"$file.sha256"
    else
        "$root/scripts/sign.sh" "$file"
        gh release upload "$tag" --repo "$release_repo" -- "$file.sig"
    fi
done
for file in "${assistants[@]}"; do
    digest=$(asset_field "$index" "$file" 3)
    if [[ -z $digest ]]; then
        gh release upload "$tag" --repo "$release_repo" -- "$file"
    else
        [[ $digest == "sha256:$(sha256sum -- "$file" | cut -d' ' -f1)" ]] || die "$file already has different bytes"
    fi
done

printf '%s\n' "$SSH_KEY" >"$scratch/key"
chmod 600 "$scratch/key"
printf '%s\n' 'frs.sourceforge.net ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOQD35Ujalhh+JJkPvMckDlhu4dS7WH6NsOJ15iGCJLC' >"$scratch/known_hosts"
rsync --archive --relative --ignore-existing --partial-dir=.partial \
    -e "ssh -i $scratch/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$scratch/known_hosts" \
    -- "${mirror_files[@]}" \
    "$SOURCEFORGE_USER@frs.sourceforge.net:/home/frs/project/crownos/$tag/"
