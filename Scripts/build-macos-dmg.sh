#!/bin/sh
set -euo pipefail

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cache_root=$(/usr/bin/python3 "$project_dir/Scripts/build_cache.py")
tmp_root=${TELISTEN_MAC_TMP_ROOT:-$cache_root/TelistenMacTmp}
build_root=${TELISTEN_MAC_BUILD_ROOT:-$cache_root/TelistenMacBuild}
source_packages_dir=${TELISTEN_SWIFT_PACKAGES:-$cache_root/TelistenSwiftPackages}
dmg_work_dir=${TELISTEN_MAC_DMG_WORK_DIR:-$cache_root/TelistenMacDmg}
framework_zip=${TELISTEN_FRAMEWORK_ZIP:-$cache_root/TDLibFramework.zip}
build_log=${TELISTEN_MAC_BUILD_LOG:-$cache_root/Telisten-macOS-13.0-build.log}
code_signing_allowed=${TELISTEN_CODE_SIGNING_ALLOWED:-YES}
allow_provisioning_updates=${TELISTEN_ALLOW_PROVISIONING_UPDATES:-YES}
minimum_os='13.0'
framework_url='https://github.com/Swiftgram/TDLibFramework/releases/download/1.8.69-6126ecae/TDLibFramework.zip'
framework_sha256='97c34692d08d1bde70e73c97d2ac6afae1c0009416018509c78a7d939ebdc00c'
framework_artifacts_dir="$source_packages_dir/artifacts/tdlibframework/TDLibFramework"
framework_bundle="$framework_artifacts_dir/TDLibFramework.xcframework"
configuration=Release
architectures_to_build="arm64 x86_64"
only_active_arch=NO
if [ "$#" -eq 1 ] && [ "$1" = "--fast" ]; then
  # Keep the development build database separate from universal releases.
  configuration=Debug
  architectures_to_build=$(uname -m)
  only_active_arch=YES
  build_root="$build_root/Fast"
  build_log=${TELISTEN_MAC_BUILD_LOG:-$cache_root/Telisten-macOS-fast-build.log}
elif [ "$#" -ne 0 ]; then
  echo "Usage: $0 [--fast]" >&2
  exit 1
fi
app="$build_root/Products/$configuration/Telisten.app"
dmg="${TELISTEN_MAC_DMG:-$project_dir/Telisten-macOS-13.0.dmg}"

case "$code_signing_allowed" in
  YES|NO) ;;
  *) echo 'TELISTEN_CODE_SIGNING_ALLOWED must be YES or NO.' >&2; exit 1 ;;
esac
case "$allow_provisioning_updates" in
  YES|NO) ;;
  *) echo 'TELISTEN_ALLOW_PROVISIONING_UPDATES must be YES or NO.' >&2; exit 1 ;;
esac

mkdir -p "$tmp_root" "$source_packages_dir" "$build_root/Products" "$build_root/Intermediates"
chmod 700 "$tmp_root"
export TMPDIR="$tmp_root"

if [ -f "$project_dir/.env" ] || { [ -n "${TELEGRAM_API_ID:-}" ] && [ -n "${TELEGRAM_API_HASH:-}" ]; }; then
  "$project_dir/Scripts/generate-local-config.sh"
elif [ ! -f "$project_dir/.local/Telegram.xcconfig" ]; then
  echo 'Missing Telegram credentials. Set TELEGRAM_API_ID and TELEGRAM_API_HASH, or create .env first.' >&2
  exit 1
fi

cd "$project_dir"
resolved=Telisten.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
# Only skip explicit resolution after a successful resolve for this lockfile.
if [ "$configuration" = Release ] || [ ! -f "$source_packages_dir/workspace-state.json" ] ||
   [ ! -f "$framework_bundle/macos-arm64_x86_64/TDLibFramework.framework/Versions/A/TDLibFramework" ] ||
   ! cmp -s "$resolved" "$source_packages_dir/.telisten-resolved"; then
  if [ ! -f "$framework_zip" ] || ! printf '%s  %s\n' "$framework_sha256" "$framework_zip" | shasum -a 256 --check --status; then
    echo "Downloading TDLibFramework to $framework_zip"
    curl --fail --location --silent --show-error "$framework_url" -o "$framework_zip.download"
    printf '%s  %s\n' "$framework_sha256" "$framework_zip.download" | shasum -a 256 --check --status
    mv -f "$framework_zip.download" "$framework_zip"
  fi

  if [ ! -d "$framework_bundle/macos-arm64_x86_64/TDLibFramework.framework" ]; then
    mkdir -p "$framework_artifacts_dir"
    unzip -q -o "$framework_zip" -d "$framework_artifacts_dir"
  fi
  if [ ! -d "$framework_bundle/macos-arm64_x86_64/TDLibFramework.framework" ]; then
    echo "TDLibFramework macOS universal slice is missing from $framework_bundle" >&2
    exit 1
  fi

  xcodebuild -resolvePackageDependencies \
    -project Telisten.xcodeproj -scheme Telisten-macOS -derivedDataPath "$build_root/DerivedData" \
    -clonedSourcePackagesDirPath "$source_packages_dir" \
    -onlyUsePackageVersionsFromResolvedFile
  cp "$resolved" "$source_packages_dir/.telisten-resolved"
fi
bash "$project_dir/Scripts/build-macos-tdlib.sh"

echo "Building Telisten-macOS $configuration ($architectures_to_build) with minimum macOS $minimum_os"
echo "Code signing allowed: $code_signing_allowed"
echo "Allow provisioning updates: $allow_provisioning_updates"
set --
if [ "$allow_provisioning_updates" = 'YES' ]; then
  set -- -allowProvisioningUpdates
fi
if [ "$configuration" = Debug ]; then
  set -- "$@" -skipPackageUpdates SWIFT_COMPILATION_MODE=incremental
fi
xcodebuild "$@" \
  -project Telisten.xcodeproj \
  -target Telisten-macOS \
  -configuration "$configuration" \
  -sdk macosx \
  -clonedSourcePackagesDirPath "$source_packages_dir" \
  -disableAutomaticPackageResolution \
  MODULE_CACHE_DIR="$build_root/ModuleCache.noindex" \
  SYMROOT="$build_root/Products" \
  OBJROOT="$build_root/Intermediates" \
  MACOSX_DEPLOYMENT_TARGET="$minimum_os" \
  ARCHS="$architectures_to_build" \
  ONLY_ACTIVE_ARCH="$only_active_arch" \
  CODE_SIGNING_ALLOWED="$code_signing_allowed" \
  build 2>&1 | tee "$build_log"

if [ ! -d "$app" ]; then
  echo "Build did not produce $app" >&2
  exit 1
fi

minimum_os_in_app=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")
architectures=$(lipo -archs "$app/Contents/MacOS/Telisten")
if [ "$minimum_os_in_app" != "$minimum_os" ]; then
  echo "Expected LSMinimumSystemVersion $minimum_os, got $minimum_os_in_app" >&2
  exit 1
fi
for architecture in $architectures_to_build; do
  case " $architectures " in
    *" $architecture "*) ;;
    *) echo "Expected $architecture app binary, got: $architectures" >&2; exit 1 ;;
  esac
done

if [ "$code_signing_allowed" = 'YES' ]; then
  codesign --verify --deep --strict "$app"
  signing_details=$(codesign -dv --verbose=4 "$app" 2>&1)
  case "$signing_details" in
    *'Signature=adhoc'*|*'TeamIdentifier=not set'*)
      echo 'The app is not team-signed; Keychain access may fail.' >&2
      exit 1
      ;;
  esac
else
  echo 'Warning: this unsigned build may not be able to save Telegram sessions in Keychain.' >&2
fi

if grep -q "built for newer 'macOS' version" "$build_log"; then
  echo 'A linked framework still targets a newer macOS version; refusing to package it as macOS 13 compatible.' >&2
  exit 1
fi

if [ "$configuration" = Debug ]; then
  echo "Built $app ($architectures)"
  exit 0
fi

# Renewal only needs Xcode to refresh its local signing profiles.
if [ "${TELISTEN_MAC_SKIP_DMG:-NO}" = 'YES' ]; then
  exit 0
fi

rm -rf "$dmg_work_dir"
mkdir -p "$dmg_work_dir/Stage"
ditto "$app" "$dmg_work_dir/Stage/Telisten.app"
# Let users drag the app into the Mac's Applications folder from the mounted DMG.
ln -s /Applications "$dmg_work_dir/Stage/Applications"
hdiutil create -quiet -volname Telisten -srcfolder "$dmg_work_dir/Stage" -format UDZO "$dmg_work_dir/Telisten-macOS-13.0.dmg"
hdiutil verify -quiet "$dmg_work_dir/Telisten-macOS-13.0.dmg"
mv -f "$dmg_work_dir/Telisten-macOS-13.0.dmg" "$dmg"

echo "Created $dmg"
echo "Minimum macOS: $minimum_os_in_app"
echo "Architectures: $architectures"
ls -lh "$dmg"
