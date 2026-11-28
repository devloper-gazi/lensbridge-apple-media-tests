#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/media-tests.XXXXXXXX")
simulator=""
capture_pid=""
cleanup() {
    if [[ -n "$capture_pid" ]]; then
        kill "$capture_pid" >/dev/null 2>&1 || true
        wait "$capture_pid" >/dev/null 2>&1 || true
    fi
    if [[ -n "$simulator" ]]; then
        xcrun simctl shutdown "$simulator" >/dev/null 2>&1 || true
        xcrun simctl delete "$simulator" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
xcodebuild -version
archive="$work/xcodegen.zip"
curl --fail --location --retry 2 --connect-timeout 15 --max-time 120 --proto '=https' \
    https://github.com/yonaskolb/XcodeGen/releases/download/2.44.1/xcodegen.zip --output "$archive"
printf '%s  %s\n' a2e905fb68446e9bb4008cdfe2e13e3f176d0cbcca828b71770f8e53fca91b73 "$archive" | shasum -a 256 --check
unzip -q "$archive" -d "$work"
# Generate the hosted test project alongside an exact copy of its local package.
lab="$work/package"
project="$lab/SimulatorHost"
mkdir -p "$project"
cp "$root/Package.swift" "$lab/"
cp -R "$root/Sources" "$root/Tests" "$lab/"
cp "$root/SimulatorHost/project.yml" "$root/SimulatorHost/DisplayTestHost.swift" "$project/"
cp "$root/SimulatorHost/CameraClient.swift" "$root/SimulatorHost/CameraPermissionTests.swift" "$project/"
"$work/xcodegen/bin/xcodegen" generate --spec "$project/project.yml" --project "$project"
xcrun simctl list -j runtimes > "$work/runtimes.json"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
python3 - "$work/runtimes.json" "$sdk" > "$work/device" <<'PY'
import json, sys
from pathlib import Path
sdk = tuple(int(x) for x in sys.argv[2].split(".")[:2])
options = []
for runtime in json.loads(Path(sys.argv[1]).read_text())["runtimes"]:
    if not runtime.get("isAvailable") or ".iOS-" not in runtime["identifier"]:
        continue
    version = tuple(int(x) for x in runtime["version"].split(".")[:2])
    if version[0] < 16 or version > sdk:
        continue
    for device in runtime.get("supportedDeviceTypes", []):
        if device["identifier"] == "com.apple.CoreSimulator.SimDeviceType.iPhone-13":
            options.append((version, device["name"], runtime["identifier"], device["identifier"]))
if not options:
    sys.exit("No installed runtime supports iPhone 13 with the current Xcode SDK")
_, name, runtime, device = max(options)
print(runtime, device, sep="\n")
print("Testing " + name + " on " + runtime, file=sys.stderr)
PY
runtime=$(sed -n '1p' "$work/device")
device=$(sed -n '2p' "$work/device")
simulator=$(xcrun simctl create "LensBridge media test $$" "$device" "$runtime")
if [[ -n "${MEDIA_SAMPLE_ARTIFACT_DIR:-}" ]]; then
    mkdir -p "$MEDIA_SAMPLE_ARTIFACT_DIR"
    {
        xcodebuild -version
        printf 'SDK %s\nRuntime %s\nModel %s\nSimulator %s\n' "$sdk" "$runtime" "$device" "$simulator"
    } > "$MEDIA_SAMPLE_ARTIFACT_DIR/environment.txt"
fi
xcrun simctl bootstatus "$simulator" -b
client=dev.lensbridge.tests.ordinarycamera
destination="platform=iOS Simulator,id=$simulator"
xcodebuild build -project "$project/DisplayTestHost.xcodeproj" -scheme CameraClient \
    -destination "$destination" -derivedDataPath "$work/ClientBuild"
xcrun simctl install "$simulator" "$work/ClientBuild/Build/Products/Debug-iphonesimulator/CameraClient.app"
# Simulator service support varies by runtime. The ordinary app also checks its actual
# authorization and requests permission through AVFoundation when it is undetermined.
if ! xcrun simctl privacy "$simulator" grant camera "$client"; then
    echo "Camera grant unavailable through simctl; checking the app's normal permission flow."
fi
xcodebuild test -project "$project/DisplayTestHost.xcodeproj" -scheme CameraClient \
    -destination "$destination" -derivedDataPath "$work/ClientBuild" -parallel-testing-enabled NO
client_data=$(xcrun simctl get_app_container "$simulator" "$client" data)
python3 -m json.tool "$client_data/Documents/camera-report.json"
probe="$work/camera-probe"
bash "$root/SimulatorHost/probe-camera.sh" "$probe"
xcrun simctl spawn "$simulator" "$probe" > "$work/discovery-before.json"
python3 -m json.tool "$work/discovery-before.json"
if [[ -n "${MEDIA_SAMPLE_ARTIFACT_DIR:-}" ]]; then
    mkdir -p "$MEDIA_SAMPLE_ARTIFACT_DIR"
    cp "$work/discovery-before.json" "$MEDIA_SAMPLE_ARTIFACT_DIR/"
    cp "$client_data/Documents/camera-report.json" "$MEDIA_SAMPLE_ARTIFACT_DIR/foreground-camera-baseline.json"
fi
python3 "$root/SimulatorHost/capture.py" "$simulator" "$probe" > "$work/capture.log" 2>&1 &
capture_pid=$!
rc=0
xcodebuild test -project "$project/DisplayTestHost.xcodeproj" -scheme DisplayTestHost \
    -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath "$work/DerivedData" \
    -parallel-testing-enabled NO -resultBundlePath "$work/tests.xcresult" || rc=$?
cat "$work/capture.log"
if [[ -n "${MEDIA_SAMPLE_ARTIFACT_DIR:-}" && -d "$work/tests.xcresult" ]]; then
    mkdir -p "$MEDIA_SAMPLE_ARTIFACT_DIR"
    xcrun xcresulttool export attachments --path "$work/tests.xcresult" --output-path "$MEDIA_SAMPLE_ARTIFACT_DIR/display"
fi
if (( rc != 0 )); then exit "$rc"; fi
xcrun xcresulttool get test-results summary --path "$work/tests.xcresult" > "$work/summary.json"
if [[ -n "${MEDIA_SAMPLE_ARTIFACT_DIR:-}" ]]; then
    cp "$work/summary.json" "$MEDIA_SAMPLE_ARTIFACT_DIR/"
fi
python3 - "$work/summary.json" <<'PY'
import json, sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
print(json.dumps(summary, indent=2))
if summary.get("passedTests") != 11 or summary.get("failedTests") != 0 or summary.get("skippedTests") != 0:
    sys.exit("Expected all eleven media tests to pass on the iPhone simulator")
PY
if [[ -n "${MEDIA_SAMPLE_ARTIFACT_DIR:-}" ]]; then
    name=LensBridgeMediaSampleTests
    products="$work/DerivedData/Build/Products/Debug-iphonesimulator"
    suffix="PlugIns/$name.xctest/$name"
    product="$products/DisplayTestHost.app/$suffix"
    if [[ ! -f "$product" ]]; then
        installed=$(xcrun simctl get_app_container "$simulator" dev.lensbridge.media.displaytests app)
        product="$installed/$suffix"
    fi
    if [[ ! -f "$product" ]]; then product="$products/$name.xctest/$name"; fi
    xcrun vtool -show-build "$product" | grep -E 'platform[[:space:]]+IOSSIMULATOR'
    cp "$product" "$MEDIA_SAMPLE_ARTIFACT_DIR/$name"
    (cd "$MEDIA_SAMPLE_ARTIFACT_DIR" && shasum -a 256 "$name" > SHA256SUMS)
fi
