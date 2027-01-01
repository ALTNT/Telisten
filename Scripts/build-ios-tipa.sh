#!/bin/sh
set -euo pipefail

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cache_root=$(/usr/bin/python3 "$project_dir/Scripts/build_cache.py")
tmp_root=${TELISTEN_TMP_ROOT:-$cache_root/TelistenTmp}
build_root=${TELISTEN_BUILD_ROOT:-$cache_root/TelistenBuild}
source_packages_dir=${TELISTEN_SWIFT_PACKAGES:-$cache_root/TelistenSwiftPackages}
tipa_work_dir=${TELISTEN_TIPA_WORK_DIR:-$cache_root/TelistenTipa}
framework_zip=${TELISTEN_FRAMEWORK_ZIP:-$cache_root/TDLibFramework.zip}
build_log=${TELISTEN_BUILD_LOG:-$cache_root/Telisten-iOS-16.3-build.log}
framework_url='https://github.com/Swiftgram/TDLibFramework/releases/download/1.8.69-6126ecae/TDLibFramework.zip'
framework_sha256='97c34692d08d1bde70e73c97d2ac6afae1c0009416018509c78a7d939ebdc00c'
framework_artifacts_dir="$source_packages_dir/artifacts/tdlibframework/TDLibFramework"
framework_bundle="$framework_artifacts_dir/TDLibFramework.xcframework"
app="$build_root/Products/Release-iphoneos/Telisten.app"
tipa="$project_dir/Telisten-iOS-16.3.tipa"
# Match the existing TrollStore installation without changing ordinary Release builds.
tipa_bundle_id=ad.neko.player

mkdir -p "$tmp_root" "$source_packages_dir" "$build_root/Products" "$build_root/Intermediates"
chmod 700 "$tmp_root"
export TMPDIR="$tmp_root"

if [ -f "$project_dir/.env" ] || { [ -n "${TELEGRAM_API_ID:-}" ] && [ -n "${TELEGRAM_API_HASH:-}" ]; }; then
  "$project_dir/Scripts/generate-local-config.sh"
elif [ ! -f "$project_dir/.local/Telegram.xcconfig" ]; then
  echo 'Missing Telegram credentials. Set TELEGRAM_API_ID and TELEGRAM_API_HASH, or create .env first.' >&2
  exit 1
fi

if [ ! -f "$framework_zip" ] || ! printf '%s  %s\n' "$framework_sha256" "$framework_zip" | shasum -a 256 --check --status; then
  echo "Downloading TDLibFramework to $framework_zip"
  curl --fail --location --silent --show-error "$framework_url" -o "$framework_zip.download"
  printf '%s  %s\n' "$framework_sha256" "$framework_zip.download" | shasum -a 256 --check --status
  mv -f "$framework_zip.download" "$framework_zip"
fi

if [ ! -f "$framework_bundle/ios-arm64/TDLibFramework.framework/TDLibFramework" ]; then
  mkdir -p "$framework_artifacts_dir"
  unzip -q -o "$framework_zip" \
    'TDLibFramework.xcframework/Info.plist' \
    'TDLibFramework.xcframework/ios-arm64/*' \
    -d "$framework_artifacts_dir"
fi
if [ ! -f "$framework_bundle/ios-arm64/TDLibFramework.framework/TDLibFramework" ]; then
  echo "TDLibFramework iOS arm64 slice is missing from $framework_bundle" >&2
  exit 1
fi

cd "$project_dir"
echo "Building Telisten-iOS with Xcode 16.2 / iOS 18.2 SDK"
xcodebuild \
  -project Telisten.xcodeproj \
  -target Telisten-iOS \
  -configuration Release \
  -sdk iphoneos18.2 \
  -clonedSourcePackagesDirPath "$source_packages_dir" \
  MODULE_CACHE_DIR="$build_root/ModuleCache.noindex" \
  SYMROOT="$build_root/Products" \
  OBJROOT="$build_root/Intermediates" \
  TELISTEN_IOS_BUNDLE_ID="$tipa_bundle_id" \
  CODE_SIGNING_ALLOWED=NO \
  build 2>&1 | tee "$build_log"

if [ ! -d "$app" ]; then
  echo "Build did not produce $app" >&2
  exit 1
fi
minimum_os=$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$app/Info.plist")
architectures=$(lipo -archs "$app/Telisten")
if [ "$minimum_os" != '16.3' ]; then
  echo "Expected MinimumOSVersion 16.3, got $minimum_os" >&2
  exit 1
fi
case " $architectures " in
  *' arm64 '*) ;;
  *) echo "Expected arm64 app binary, got: $architectures" >&2; exit 1 ;;
esac

rm -rf "$tipa_work_dir"
mkdir -p "$tipa_work_dir/Payload"
ditto "$app" "$tipa_work_dir/Payload/Telisten.app"

# CODE_SIGNING_ALLOWED=NO omits the entitlement blob. Embed it in an ad-hoc
# signature so TrollStore can preserve Wi-Fi access when it signs the app.
packaged_app="$tipa_work_dir/Payload/Telisten.app"
package_entitlements="$tipa_work_dir/Telisten.entitlements"
cp "$project_dir/Telisten/Telisten-iOS.entitlements" "$package_entitlements"
keychain_prefix=$(/usr/libexec/PlistBuddy -c 'Print :TelistenKeychainAccessGroupPrefix' "$app/Info.plist")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
if [ "$bundle_id" != "$tipa_bundle_id" ]; then
  echo "Expected TrollStore bundle ID $tipa_bundle_id, got $bundle_id" >&2
  exit 1
fi
/usr/libexec/PlistBuddy -c "Set :keychain-access-groups:0 ${keychain_prefix}${bundle_id}" "$package_entitlements"
for framework in "$packaged_app"/Frameworks/*.framework; do
  [ -d "$framework" ] || continue
  codesign --force --sign - "$framework"
done
codesign --force --sign - --entitlements "$package_entitlements" "$packaged_app"
codesign --verify --deep --strict "$packaged_app"
codesign -d --entitlements :- "$packaged_app" > "$tipa_work_dir/embedded-entitlements.plist" 2>/dev/null
wifi_entitlement=$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.networking.wifi-info' "$tipa_work_dir/embedded-entitlements.plist")
if [ "$wifi_entitlement" != 'true' ]; then
  echo 'Packaged app is missing the Wi-Fi information entitlement' >&2
  exit 1
fi

ditto -c -k --sequesterRsrc --keepParent \
  "$tipa_work_dir/Payload" \
  "$tipa_work_dir/Telisten-iOS-16.3.tipa.zip"
mv -f "$tipa_work_dir/Telisten-iOS-16.3.tipa.zip" "$tipa"
unzip -tqq "$tipa"

echo "Created $tipa"
echo "Minimum iOS: $minimum_os"
echo "Architectures: $architectures"
ls -lh "$tipa"
