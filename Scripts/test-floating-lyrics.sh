#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/swift-test-cache.sh
test_directory=$(mktemp -d "$TMPDIR/telisten-floating-lyrics.XXXXXX")
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -module-cache-path "$module_cache" -swift-version 6 -parse-as-library \
  Telisten/Core/Models.swift Telisten/Lyrics/FloatingLyricExcerpt.swift \
  Tests/FloatingLyricsTests.swift -o "$test_directory/lyrics-tests"
"$test_directory/lyrics-tests"
