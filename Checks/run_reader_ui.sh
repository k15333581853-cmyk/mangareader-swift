#!/usr/bin/env bash
set -euo pipefail

scope=${1:?Missing test scope}
work_dir=${2:?Missing test work directory}
output_dir=${3:?Missing test evidence directory}
mkdir -p "$work_dir" "$output_dir"

if ! ruby -e 'require "xcodeproj"' 2>/dev/null; then
  gem install --user-install xcodeproj --no-document
fi
ruby Checks/prepare-pagecurl-ui.rb

device=$(xcrun simctl list devices available --json | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
runtime = max(key for key in devices if key.startswith("com.apple.CoreSimulator.SimRuntime.iOS-26-"))
iphones = [device for device in devices[runtime] if device["name"].startswith("iPhone")]
preferred = next((device for device in iphones if device["name"] == "iPhone 17 Pro Max"), iphones[0])
print(preferred["udid"])')
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b

# The scoped reader tests use just the local WebDAV JSON fixture.
if [[ "$scope" == continuous ]]; then
  : > "$work_dir/owner.pdf"
else
check="$work_dir/OnlinePDFCheck"
xcrun swiftc -swift-version 5 -parse-as-library Sources/ComicTypes.swift Sources/WebDAV.swift Sources/RemotePDF.swift Checks/OnlinePDFCheck.swift -o "$check"
"$check" --fixture "$work_dir/online.pdf"
fi
python3 Checks/online_pdf_fixture.py "$work_dir/owner.pdf" "$work_dir/ui-online-port" 19187 &
fixture_pid=$!
trap 'kill "$fixture_pid" 2>/dev/null || true' EXIT
for attempt in {1..25}; do
  if test -s "$work_dir/ui-online-port"; then break; fi
  sleep 0.2
done
test -s "$work_dir/ui-online-port"
if [[ "$scope" != continuous ]]; then
  "$check" "$(cat "$work_dir/ui-online-port")" --cancelled-prefetch
fi

test_args=(-parallel-testing-enabled NO)
case "$scope" in
  full) ;;
  continuous)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testNativeStrip
      -only-testing:MangaReaderUITests/PageCurlUITests/testStripOpenMiddle
      -only-testing:MangaReaderUITests/PageCurlUITests/testDanmakuBinding
      -only-testing:MangaReaderUITests/PageCurlUITests/testStripContinuation
      -only-testing:MangaReaderUITests/PageCurlUITests/testVolumeContents
    ) ;;
  downloads)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testDefaultVerticalReading
      -only-testing:MangaReaderUITests/PageCurlUITests/testEbookLibrary
      -only-testing:MangaReaderUITests/PageCurlUITests/testShelfDownloadMenu
      -only-testing:MangaReaderUITests/PageCurlUITests/testStripContinuation
      -only-testing:MangaReaderUITests/PageCurlUITests/testWebDAVDownloadThenImport
      -only-testing:MangaReaderUITests/PageCurlUITests/testWebDAVMusicGroup
    ) ;;
  turns)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testDefaultVerticalReading
      -only-testing:MangaReaderUITests/PageCurlUITests/testEbookLibrary
    ) ;;
  local-import)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testLocalPickerPDF
      -only-testing:MangaReaderUITests/PageCurlUITests/testLocalBatchPickerPDF
      -only-testing:MangaReaderUITests/PageCurlUITests/testViewPDFImportedFromLocalInbox
    ) ;;
  redesign)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testAudioShelves
      -only-testing:MangaReaderUITests/PageCurlUITests/testEbookLibrary
      -only-testing:MangaReaderUITests/PageCurlUITests/testReaderRedesign
      -only-testing:MangaReaderUITests/PageCurlUITests/testVolumeContents
      -only-testing:MangaReaderUITests/PageCurlUITests/testLibraryManagement
      -only-testing:MangaReaderUITests/PageCurlUITests/testStorageManagement
      -only-testing:MangaReaderUITests/PageCurlUITests/testDefaultVerticalReading
    ) ;;
  directory)
    test_args+=(-only-testing:MangaReaderUITests/PageCurlUITests/testLibraryManagement) ;;
  strip)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testSharedComicResolution
      -only-testing:MangaReaderUITests/PageCurlUITests/testBasicStripScreenWidth
      -only-testing:MangaReaderUITests/PageCurlUITests/testContinuousStripAutomaticReading
      -only-testing:MangaReaderUITests/PageCurlUITests/testLargePDFStripRendersAtDisplayResolution
      -only-testing:MangaReaderUITests/PageCurlUITests/testSupplied567PagePDF
    ) ;;
  features)
    test_args+=(
      -only-testing:MangaReaderUITests/PageCurlUITests/testEnhancementImageControls
      -only-testing:MangaReaderUITests/PageCurlUITests/testEnhancementPDFControls
      -only-testing:MangaReaderUITests/PageCurlUITests/testLibraryManagement
      -only-testing:MangaReaderUITests/PageCurlUITests/testDefaultVerticalReading
      -only-testing:MangaReaderUITests/PageCurlUITests/testStorageManagement
      -only-testing:MangaReaderUITests/PageCurlUITests/testSmoothingImages
      -only-testing:MangaReaderUITests/PageCurlUITests/testSmoothingPDF
    ) ;;
  *) printf 'Unknown reader test scope: %s\n' "$scope" >&2; exit 2 ;;
esac

test_status=0
xcodebuild -project MangaReader.xcodeproj -scheme PageCurlCheck -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" \
  -derivedDataPath "$work_dir/PageCurlUI" -resultBundlePath "$work_dir/PageCurl.xcresult" \
  ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- "${test_args[@]}" test \
  2>&1 | tee "$output_dir/ui-test.log" || test_status=$?
xcrun xcresulttool export attachments --path "$work_dir/PageCurl.xcresult" --output-path "$output_dir/screenshots" || true
python3 Checks/verify_ui_execution.py --scope "$scope" --log "$output_dir/ui-test.log" --real-pdf "$work_dir/real.pdf"
# Reuse exactly the simulator products tested on iPhone. Provision a matching
# device type if the runtime has no pre-created Air or mini.
if [[ "$scope" == downloads && "$test_status" == 0 ]]; then
  xcrun simctl shutdown "$device" || true
  for family in mini Air; do
    tablet=$(python3 - "$family" <<'PY'
import json, subprocess, sys
def sim(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True).strip()
inventory = json.loads(sim("list", "--json"))
runtime = max((r for r in inventory["runtimes"] if r["isAvailable"] and r["name"].startswith("iOS 26.")),
              key=lambda r: tuple(map(int, r["version"].split("."))))
family = "iPad " + sys.argv[1]
types = [t for t in runtime.get("supportedDeviceTypes", inventory["devicetypes"]) if t["name"].startswith(family)]
if not types:
    raise SystemExit("No compatible " + family)
target = next((t for t in reversed(types) if "11-inch" in t["name"] or "A17" in t["name"]), types[-1])
existing = next((d for d in inventory["devices"].get(runtime["identifier"], [])
                 if d["isAvailable"] and d.get("deviceTypeIdentifier") == target["identifier"]), None)
print(target["name"], runtime["name"], file=sys.stderr)
print(existing["udid"] if existing else sim("create", target["name"], target["identifier"], runtime["identifier"]))
PY
)
    xcrun simctl boot "$tablet"
    xcrun simctl bootstatus "$tablet" -b
    bundle="$work_dir/$family.xcresult"
    log="$output_dir/$family.log"
    xcodebuild -project MangaReader.xcodeproj -scheme PageCurlCheck -configuration Debug \
      -destination "platform=iOS Simulator,id=$tablet" -derivedDataPath "$work_dir/PageCurlUI" \
      -resultBundlePath "$bundle" -parallel-testing-enabled NO \
      -only-testing:MangaReaderUITests/PageCurlUITests/testTabletReading test-without-building \
      2>&1 | tee "$log" || test_status=$?
    xcrun xcresulttool export attachments --path "$bundle" --output-path "$output_dir/$family"
    xcrun simctl shutdown "$tablet"
    grep -q "testTabletReading.*passed" "$log" || test_status=1
  done
fi
exit "$test_status"
