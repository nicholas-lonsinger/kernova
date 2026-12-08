#!/usr/bin/env bash
# Installs the swiffery release pinned below — its macOS archive, downloaded
# from GitHub and checked against the pinned SHA-256 before it is unpacked —
# into the machine's tool cache (Tools/lib/tool-cache.sh), and prints its path.
#
# Status text goes to stderr: stdout carries the path alone, so callers can
# read it with a command substitution.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=lib/tool-cache.sh
. "$root/Tools/lib/tool-cache.sh"

version=v0.1.0
checksum=fff7c71896b446e79aaa1bf6cfda763b6f8ae5d2f5717246302bf5164e042b00
url="https://github.com/nicholas-lonsinger/swiffery/releases/download/$version/swiffery-$version-macos-universal.tar.gz"

build_swiffery() {
    local entry=$1 archive=$2/swiffery.tar.gz actual
    if ! curl -fsSL --output "$archive" "$url"; then
        echo "install-swiffery.sh: could not download $url" >&2
        return 1
    fi
    actual=$("${tool_sha256[@]}" "$archive" | cut -c 1-64)
    if [ "$actual" != "$checksum" ]; then
        echo "install-swiffery.sh: $url has SHA-256 $actual, not the pinned $checksum" >&2
        return 1
    fi
    tar -xzf "$archive" -C "$entry" swiffery
}

verify_swiffery() {
    "$1/swiffery" --help >/dev/null
}

dir=$(tool_install build_swiffery verify_swiffery swiffery "$version" "$checksum" --)
printf '%s\n' "$dir/swiffery"
