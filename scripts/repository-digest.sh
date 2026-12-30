#!/usr/bin/env bash
# Identify the exact set of package bytes in a hardware qualification.
set -euo pipefail
export LC_ALL=C
cd -- "${1:?usage: repository-digest.sh DIRECTORY}"
for package in *.pkg.tar.zst; do
    [[ -f $package && ! -L $package && $package =~ ^[a-zA-Z0-9][a-zA-Z0-9@.+:_-]+$ ]] ||
        { printf 'missing or invalid package %s\n' "$package" >&2; exit 1; }
done
sha256sum -- *.pkg.tar.zst | sha256sum | cut -d' ' -f1
