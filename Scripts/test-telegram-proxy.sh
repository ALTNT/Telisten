#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/swift-test-cache.sh
test_directory=$(mktemp -d "$TMPDIR/telisten-proxy-tests.XXXXXX")
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -module-cache-path "$module_cache" -swift-version 6 -parse-as-library \
  Telisten/Core/TelegramProxyConfiguration.swift Tests/TelegramProxyTests.swift \
  -o "$test_directory/proxy-tests"
"$test_directory/proxy-tests"
