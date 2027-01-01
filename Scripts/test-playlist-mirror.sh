#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/swift-test-cache.sh
test_directory=$(mktemp -d "$TMPDIR/telisten-playlist-build.XXXXXX")
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -module-cache-path "$module_cache" -swift-version 6 -parse-as-library \
  Telisten/Core/Models.swift Telisten/Storage/LocalLibraryStore.swift \
  Tests/PlaylistMirrorTests.swift -o "$test_directory/playlist-mirror-tests"
"$test_directory/playlist-mirror-tests"
