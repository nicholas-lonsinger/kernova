#!/usr/bin/env bash
# The dead-code scan `make dead-code` runs under the checkout's build lock:
# swiffery (Tools/install-swiffery.sh) over two builds of the checkout as it
# is on disk — a macOS Debug build of the Kernova and KernovaBench schemes, and
# KernovaKit with its tests built for Linux in the image `make test-linux`
# runs in — each scanned, then combined. Prints swiffery's report and exits
# with its status: 0 when the report lists nothing, 1 when it lists something,
# 2 when the scan could not run, a failed build included. The builds' output
# goes to stderr. Takes no arguments. Code only a Release or a Windows build
# compiles goes unscanned.
#
# The macOS build writes its own index store into one fixed arena with the
# compilation cache off: a compile the cache serves writes no index unit and
# leaves the unit an earlier compile wrote — after a revert, a cached scan
# reported 27 findings in code that no longer existed (Xcode 27.1).

set -uo pipefail

[ $# -eq 0 ] || { echo 'usage: Tools/dead-code.sh' >&2; exit 2; }
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

# shellcheck source=lib/xcodebuild-flags.sh
. Tools/lib/xcodebuild-flags.sh
# shellcheck source=lib/linux-tests.sh
. Tools/lib/linux-tests.sh
arena=$kernova_dead_code_derived_data
linux_scratch=KernovaKit/.build/dead-code
project_flags=()
while IFS= read -r flag; do project_flags+=("$flag"); done < <(xcodebuild_project_flags)

cannot_run() { echo "dead-code: the Linux build runs in the Linux tests' container, which needs $1" >&2; exit 2; }

swiffery=$(Tools/install-swiffery.sh) || exit 2
missing=$(linux_tests_container_up) || cannot_run "$missing"
missing=$(linux_tests_container_image HEAD) || cannot_run "$missing"
image=$(linux_tests_image HEAD) || cannot_run 'a recipe for their image in HEAD'

# Xcode registers each app it builds with Launch Services, where a copy could
# launch in place of the installed app, so the scan's are unregistered however
# the run ends.
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
trap 'find "$arena/Build/Products" -name "*.app" -type d -exec "$lsregister" -u {} \; 2>/dev/null' EXIT

for scheme in Kernova KernovaBench; do
    xcodebuild "${project_flags[@]}" -scheme "$scheme" -destination "$kernova_destination" \
        -derivedDataPath "$arena" -quiet build-for-testing \
        CODE_SIGNING_ALLOWED=NO DEBUG_INFORMATION_FORMAT=dwarf \
        COMPILER_INDEX_STORE_ENABLE=YES INDEX_ENABLE_DATA_STORE=YES \
        COMPILATION_CACHE_ENABLE_CACHING=NO >&2 || exit 2
done

# The checkout is mounted at its own path, so the paths the Linux store records
# are the files the scan reads on this Mac. The container is removed when the
# build ends, its home with it, so a dependency cache there would serve no later
# build; the scratch path keeps the package checkouts.
container run --rm --cpus 4 --memory 4g --progress none --volume "$kernova_checkout:$kernova_checkout" \
    --workdir "$kernova_checkout" --entrypoint bash "$image" -c ". Tools/lib/package-pins.sh &&
        with_package_pins KernovaKit swift build -- --build-tests --disable-dependency-cache --scratch-path $linux_scratch" \
    >&2 || exit 2

"$swiffery" scan --index-store "$arena/Index.noindex/DataStore" --root "$kernova_checkout" \
    --verdicts "$arena/macOS.json" || exit
"$swiffery" scan --index-store "$linux_scratch/out" --root "$kernova_checkout" --verdicts "$arena/Linux.json" || exit
"$swiffery" combine --exclude '**/*.pb.swift' "$arena/macOS.json" "$arena/Linux.json"
