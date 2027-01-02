#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/swift-test-cache.sh
test_directory=$(mktemp -d "$TMPDIR/telisten-lyrics-build.XXXXXX")
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -module-cache-path "$module_cache" -swift-version 6 -parse-as-library \
  Telisten/Core/Models.swift Telisten/Lyrics/LyricsService.swift Telisten/Storage/ArtworkStore.swift \
  Tests/OfflineLyricsTests.swift -o "$test_directory/offline-lyrics-tests"
"$test_directory/offline-lyrics-tests"
