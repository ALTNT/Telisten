#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/swift-test-cache.sh
test_directory=$(mktemp -d "$TMPDIR/telisten-cache-build.XXXXXX")
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -module-cache-path "$module_cache" -swift-version 6 -parse-as-library \
  Telisten/Core/Models.swift Telisten/Player/StreamingAudioResource.swift Telisten/Storage/CacheStore.swift \
  Tests/CacheStoreTests.swift -o "$test_directory/cache-tests"
"$test_directory/cache-tests"
