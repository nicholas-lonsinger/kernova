#!/usr/bin/env bash
# Installs swiffery, the dead-code scanner `make dead-code` runs
# (https://github.com/nicholas-lonsinger/swiffery), built from a fetch of the
# commit pinned below into the machine's tool cache (Tools/lib/tool-cache.sh),
# and prints its path.
#
# Status text goes to stderr: stdout carries the path alone, so callers can
# read it with a command substitution.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=lib/tool-cache.sh
. "$root/Tools/lib/tool-cache.sh"

# v0.3.0
revision=97b040fc24c3da20b38bf24f30840893f330c248

build_swiffery() {
    local entry=$1 source=$2/swiffery build_log
    git init -q "$source"
    if ! git -C "$source" fetch -q --depth 1 https://github.com/nicholas-lonsinger/swiffery.git "$revision" ||
        ! git -C "$source" checkout -q FETCH_HEAD; then
        echo "install-swiffery.sh: could not fetch swiffery $revision" >&2
        return 1
    fi
    echo "Building swiffery $revision (minutes, once per toolchain)" >&2
    # swiffery compiles with warnings as errors, so a toolchain newer than the
    # pinned commit knows can fail here: the remedy is a newer pin.
    if ! build_log=$(swift build -c release --package-path "$source" --product swiffery 2>&1); then
        printf '%s\n' "$build_log" >&2
        echo "install-swiffery.sh: swiffery $revision does not build with this toolchain: $(swift --version 2>&1 | head -1)" >&2
        return 1
    fi
    cp "$(swift build -c release --package-path "$source" --show-bin-path)/swiffery" "$entry/"
}

verify_swiffery() {
    "$1/swiffery" --version >/dev/null
}

dir=$(tool_install build_swiffery verify_swiffery swiffery "$revision" -- Tools/install-swiffery.sh)
printf '%s\n' "$dir/swiffery"
