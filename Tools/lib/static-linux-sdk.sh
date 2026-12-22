# The swift.org toolchain .swift-version pins and the Static Linux SDK built
# for it, which the Linux guest agent cross-builds with: the SDK's pin, its id
# and download, and whether they are installed.
# Sourced, never run, by every script that installs, checks or builds with
# them, and by the Linux CI job.

# shellcheck shell=bash

# The SDK release built for the pinned toolchain, and its checksum from
# https://www.swift.org/api/v1/install/releases.json. Moving .swift-version
# moves these with it; a stale pair fails the checksum rather than installing.
# shellcheck disable=SC2034 # read by the scripts that source this
STATIC_SDK_VERSION=0.1.0
# shellcheck disable=SC2034
STATIC_SDK_CHECKSUM=529e6982974de78793c8348c1459105a772f54b464a51edf074e5b9c4bfe7c73

# pinned_swift_version: the swift.org release .swift-version pins.
pinned_swift_version() {
    tr -d '[:space:]' <"$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.swift-version"
}

# static_sdk_id <swift version>: the SDK's id, which is also its bundle's name.
static_sdk_id() {
    printf 'swift-%s-RELEASE_static-linux-%s\n' "$1" "$STATIC_SDK_VERSION"
}

# static_sdk_url <swift version>: where swift.org publishes the SDK.
static_sdk_url() {
    printf 'https://download.swift.org/swift-%s-release/static-sdk/swift-%s-RELEASE/%s.artifactbundle.tar.gz\n' \
        "$1" "$1" "$(static_sdk_id "$1")"
}

# swiftly_binary: the swiftly that installs and runs the toolchain on macOS.
swiftly_binary() {
    printf '%s/bin/swiftly\n' "${SWIFTLY_HOME_DIR:-$HOME/.swiftly}"
}

# swift_sdks_dir: where SDKs for the toolchain are installed and looked up on
# macOS. KERNOVA_SWIFT_SDKS_PATH moves it; every install, check and build
# through these libraries passes it to SwiftPM as `--swift-sdks-path`.
swift_sdks_dir() {
    printf '%s\n' "${KERNOVA_SWIFT_SDKS_PATH:-$HOME/Library/org.swift.swiftpm/swift-sdks}"
}

# swiftly_toolchain_missing <swift version>: on macOS, prints swiftly or the
# toolchain when either is not installed, and nothing when both are.
swiftly_toolchain_missing() {
    if [ ! -x "$(swiftly_binary)" ]; then
        echo swiftly
    elif [ ! -d "$HOME/Library/Developer/Toolchains/swift-$1-RELEASE.xctoolchain" ]; then
        echo "Swift $1"
    fi
}

# swift_toolchain_missing <swift version>: prints the first piece of what the
# agent builds with that is not installed, and nothing when all of it is. On
# macOS that is swiftly, the toolchain and the SDK; on Linux the toolchain is
# the `swift` on PATH, so only the SDK is looked for.
swift_toolchain_missing() {
    local version=$1 id missing
    id="$(static_sdk_id "$version")"
    if [ "$(uname -s)" = Darwin ]; then
        missing="$(swiftly_toolchain_missing "$version")"
        if [ -n "$missing" ]; then
            echo "$missing"
        elif [ ! -d "$(swift_sdks_dir)/$id.artifactbundle" ]; then
            echo "$id"
        fi
    elif ! grep -qxF "$id" <<<"$(swift sdk list 2>/dev/null)"; then
        echo "$id"
    fi
}
