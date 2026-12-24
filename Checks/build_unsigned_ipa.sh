#!/usr/bin/env bash
set -euo pipefail

build_number=${1:?Missing build number}
build_dir=${2:?Missing Xcode build directory}
output_dir=${3:?Missing artifact directory}

xcodebuild -version
project_args=(
  -project MangaReader.xcodeproj
  -scheme MangaReader -configuration Release
  -destination 'generic/platform=iOS'
  -derivedDataPath "$build_dir"
)
# Use the pinned versions and let Xcode reconcile platform-specific dependencies once.
xcodebuild "${project_args[@]}" -resolvePackageDependencies -skipPackageUpdates
xcodebuild "${project_args[@]}" -disableAutomaticPackageResolution \
  CURRENT_PROJECT_VERSION="$build_number" \
  CODE_SIGNING_ALLOWED=NO build

app="$build_dir/Build/Products/Release-iphoneos/MangaReader.app"
plist="$app/Info.plist"
test -f "$app/MangaReader"
test -d "$app/Waifu2xAnime2x.mlmodelc"
test "$(/usr/libexec/PlistBuddy -c 'Print UIFileSharingEnabled' "$plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print NSAppTransportSecurity:NSAllowsLocalNetworking' "$plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" = "$build_number"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Payload" "$output_dir"
ditto "$app" "$stage/Payload/MangaReader.app"
ditto -c -k --keepParent "$stage/Payload" "$output_dir/MangaReader-unsigned.ipa"
(
  cd "$output_dir"
  unzip -tq MangaReader-unsigned.ipa
  shasum -a 256 MangaReader-unsigned.ipa > SHA256.txt
)
{
  git rev-parse HEAD
  /usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist"
  /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist"
  /usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist"
  xcodebuild -version
} > "$output_dir/BUILD.txt"
