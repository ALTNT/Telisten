#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/swift-test-cache.sh
test_directory=$(mktemp -d "$TMPDIR/telisten-playback-build.XXXXXX")
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -module-cache-path "$module_cache" -swift-version 6 -parse-as-library \
  Telisten/Core/Models.swift Telisten/Core/Formatting.swift \
  Telisten/Player/StreamingAudioResource.swift Telisten/Player/AudioPlayer.swift \
  Tests/PlaybackRegressionTests.swift -o "$test_directory/playback-tests"
"$test_directory/playback-tests"
