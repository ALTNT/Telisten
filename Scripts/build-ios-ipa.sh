#!/bin/sh
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project_dir"
ipa="$project_dir/Telisten-LiveContainer.ipa"
cache_root=$(/usr/bin/python3 "$project_dir/Scripts/build_cache.py")
tmp_root="$cache_root/TelistenIpaTmp"
build_root="$cache_root/TelistenIpaBuild"
source_packages_dir=${TELISTEN_SWIFT_PACKAGES:-$cache_root/TelistenSwiftPackages}
products="$build_root/Products"
ipa_work_dir="$cache_root/TelistenIpaWork"

if [ -f .env ] || { [ -n "${TELEGRAM_API_ID:-}" ] && [ -n "${TELEGRAM_API_HASH:-}" ]; }; then
  ./Scripts/generate-local-config.sh
elif [ ! -f .local/Telegram.xcconfig ]; then
  echo 'Missing Telegram credentials. Set TELEGRAM_API_ID and TELEGRAM_API_HASH, or create .env first.' >&2
  exit 1
fi

mkdir -p "$tmp_root" "$products" "$source_packages_dir" "$ipa_work_dir"
chmod 700 "$tmp_root"
export TMPDIR="$tmp_root"
work_dir=$(mktemp -d "$ipa_work_dir/package.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

# Keep unsigned products separate from the Personal installation and renewal builds.
echo 'Building Telisten for LiveContainer'
xcodebuild -project Telisten.xcodeproj -scheme Telisten-iOS \
  -configuration Personal -destination 'generic/platform=iOS' \
  -derivedDataPath "$build_root/DerivedData" -clonedSourcePackagesDirPath "$source_packages_dir" \
  OBJROOT="$build_root/Intermediates" -disableAutomaticPackageResolution -quiet \
  CONFIGURATION_BUILD_DIR="$products" CODE_SIGNING_ALLOWED=NO AppIdentifierPrefix= build

app="$work_dir/Payload/Telisten.app"
mkdir -p "$work_dir/Payload"
ditto "$products/Telisten.app" "$app"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
keychain_prefix=$(/usr/libexec/PlistBuddy -c 'Print :TelistenKeychainAccessGroupPrefix' "$app/Info.plist")
if [ "$bundle_id" != com.telisten.player ] || [ -n "$keychain_prefix" ] || [ -f "$app/embedded.mobileprovision" ]; then
  echo 'Expected com.telisten.player with the default keychain group and no provisioning profile.' >&2
  exit 1
fi
lipo "$app/Telisten" -verify_arch arm64

# LiveContainer re-signs the guest. Do not embed TrollStore entitlements.
for framework in "$app"/Frameworks/*.framework; do
  [ -d "$framework" ] || continue
  codesign --force --sign - "$framework"
done
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

# Replace the previous IPA only after validating the new archive.
ditto -c -k --norsrc --keepParent "$work_dir/Payload" "$work_dir/Telisten.ipa"
unzip -tqq "$work_dir/Telisten.ipa"
# Stage beside the destination so a failed cross-volume copy preserves the old IPA.
staged_ipa=$(mktemp "$project_dir/.Telisten-LiveContainer.XXXXXX")
trap 'rm -rf "$work_dir"; rm -f "$staged_ipa"' EXIT
cp "$work_dir/Telisten.ipa" "$staged_ipa"
mv -f "$staged_ipa" "$ipa"
echo "Created $ipa"
ls -lh "$ipa"
