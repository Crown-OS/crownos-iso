#!/usr/bin/env bash
# Publish the flat, legacy x86 ISO keys only. Keep the previous ISO and
# never prune an unrelated object or the versioned distribution directory.
#
#   B2_KEY_ID=... B2_APPLICATION_KEY=... b2-publish.sh FILE...
#
# Restrict the application key to one bucket. Set CROWNOS_B2_MAX_BYTES to
# the approved storage budget. The default limit is 10 GB.
# The old release is deleted only after the download Worker's /latest links,
# cached for 60 s in memory and 60 s over HTTP, can no longer point at it.
# A file that the bucket already holds with the same name and SHA-1, from an
# earlier run that stopped, is kept and not uploaded again.

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

: "${B2_KEY_ID:?B2_KEY_ID is not set}" "${B2_APPLICATION_KEY:?B2_APPLICATION_KEY is not set}"
(($#)) || die 'no files to upload'
require_tools curl jq sha1sum stat
budget_bytes=${CROWNOS_B2_MAX_BYTES:-10000000000}
[[ $budget_bytes =~ ^[1-9][0-9]{0,17}$ ]] || die "invalid B2 budget"
iso=${1##*/}
[[ $iso =~ ^crownos-[0-9]{4}\.[0-9]{2}\.[0-9]{2}-x86_64\.iso$ ]] || die "expected an x86 ISO"
[[ $# == 4 && ${2##*/} == "$iso.sig" && ${3##*/} == "$iso.sha256" && ${4##*/} == SHA256SUMS ]] ||
    die "expected ISO, detached signature, checksum and SHA256SUMS in that order"
max_attempts=8
max_backoff_seconds=64
superseded_grace_seconds=150

b2_api() {
    local call=$1 body=$2
    curl --fail-with-body --silent --show-error --retry 3 \
        -H "Authorization: $auth_token" -H 'Content-Type: application/json' \
        --data "$body" "$api_url/b2api/v3/$call"
}

account=$(curl --fail-with-body --silent --show-error --retry 3 \
    -u "$B2_KEY_ID:$B2_APPLICATION_KEY" https://api.backblazeb2.com/b2api/v3/b2_authorize_account)
auth_token=$(jq -r .authorizationToken <<<"$account")
api_url=$(jq -r .apiInfo.storageApi.apiUrl <<<"$account")
bucket_id=$(jq -er '.apiInfo.storageApi.bucketId // error("the key must be restricted to one bucket")' <<<"$account")

all_file_versions() {
    local request page
    request=$(jq -cn --arg bucket "$bucket_id" '{bucketId: $bucket, maxFileCount: 1000}')
    while [[ -n $request ]]; do
        page=$(b2_api b2_list_file_versions "$request")
        jq -c '.files[] | {fileName, fileId, contentLength, contentSha1, uploadTimestamp, action}' <<<"$page"
        request=$(jq -c --argjson request "$request" \
            'if .nextFileName then $request + {startFileName: .nextFileName, startFileId: .nextFileId} else empty end' <<<"$page")
    done
}

listed_versions=$(all_file_versions)
mapfile -t old_versions < <(jq -sc --arg current "$iso" '
    [ .[] | select(.action == "upload" and (.fileName | test("^crownos-[0-9]{4}[.][0-9]{2}[.][0-9]{2}-x86_64[.]iso$")))
      | select(.fileName != $current) ] | group_by(.fileName) | map(max_by(.uploadTimestamp)) | sort_by(.uploadTimestamp) | reverse | .[1:][].fileName' <<<"$listed_versions")

stored_bytes=$(jq -s 'map(.contentLength) | add // 0' <<<"$listed_versions")

# The file ID of the version that the bucket holds with FILE's name and SHA-1.
stored_file_id() {
    local name sha1
    name=$(basename -- "$1")
    sha1=$(sha1sum -- "$1" | cut -d' ' -f1)
    jq -rs --arg name "$name" --arg sha1 "$sha1" \
        'map(select(.fileName == $name)) | first | select(.contentSha1 == $sha1) | .fileId // empty' <<<"$listed_versions"
}

declare -A stored_ids
to_upload=()
for file; do
    stored_ids[$file]=$(stored_file_id "$file")
    [[ -n ${stored_ids[$file]} ]] || to_upload+=("$file")
done
upload_bytes=0
((${#to_upload[@]} == 0)) || upload_bytes=$(stat -c %s -- "${to_upload[@]}" | jq -s add)
((stored_bytes + upload_bytes <= budget_bytes)) ||
    die "the bucket holds $stored_bytes bytes; $upload_bytes more do not fit in the budget of $budget_bytes bytes"

upload() {
    local file=$1 name sha1 target attempt
    name=$(basename -- "$file")
    sha1=$(sha1sum -- "$file" | cut -d' ' -f1)
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        target=$(b2_api b2_get_upload_url "$(jq -cn --arg bucket "$bucket_id" '{bucketId: $bucket}')")
        if curl --fail-with-body --silent --show-error -X POST -T "$file" \
            -H "Authorization: $(jq -r .authorizationToken <<<"$target")" \
            -H "X-Bz-File-Name: $(jq -rn --arg name "$name" '$name | @uri')" \
            -H 'Content-Type: b2/x-auto' -H "X-Bz-Content-Sha1: $sha1" \
            "$(jq -r .uploadUrl <<<"$target")" | jq -r .fileId; then
            printf 'uploaded %s\n' "$name" >&2
            return
        fi
        printf 'upload of %s failed (attempt %s of %s)\n' "$name" "$attempt" "$max_attempts" >&2
        # B2 answers 429 and 503 when it is busy: wait longer each time, then ask for a new upload URL.
        sleep $(((1 << attempt) < max_backoff_seconds ? (1 << attempt) : max_backoff_seconds))
    done
    die "could not upload $name"
}

# Reject a different image with the same legacy date before publishing any metadata.
if [[ -z ${stored_ids[$1]:-} ]] && jq -se --arg iso "$iso" 'any(.fileName == $iso)' <<<"$listed_versions" >/dev/null; then
    die "the x86 ISO name is already in use: $iso"
fi

for file; do
    if [[ -n ${stored_ids[$file]} ]]; then
        printf 'kept %s, which the bucket already holds\n' "$(basename -- "$file")" >&2
    else
        upload "$file" >/dev/null
    fi
done

printf 'waiting %ss for cached /latest links to expire\n' "$superseded_grace_seconds" >&2
sleep "$superseded_grace_seconds"

for retired_iso in "${old_versions[@]}"; do
    jq -c --argjson name "$retired_iso" '
        select(.action == "upload" and (.fileName == $name or .fileName == ($name + ".sig") or .fileName == ($name + ".sha256")))
        | {fileName, fileId}' <<<"$listed_versions" | while read -r version; do
        b2_api b2_delete_file_version "$version" >/dev/null
        printf 'retired %s\n' "$(jq -r .fileName <<<"$version")" >&2
    done
done
