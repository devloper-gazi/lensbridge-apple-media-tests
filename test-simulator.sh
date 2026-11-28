#!/usr/bin/env bash
set -euo pipefail
work=$(mktemp -d "${TMPDIR:-/tmp}/media-tests.XXXXXXXX")
simulator=""
cleanup() {
    if [[ -n "$simulator" ]]; then
        xcrun simctl shutdown "$simulator" >/dev/null 2>&1 || true
        xcrun simctl delete "$simulator" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
xcodebuild -version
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
        if device["name"].startswith("iPhone"):
            options.append((device["name"] == "iPhone 13", version, device["name"], runtime["identifier"], device["identifier"]))
if not options:
    sys.exit("No available iPhone Simulator compatible with the current Xcode SDK")
_, _, name, runtime, device = max(options)
print(runtime, device, sep="\n")
print("Testing " + name + " on " + runtime, file=sys.stderr)
PY
runtime=$(sed -n '1p' "$work/device")
device=$(sed -n '2p' "$work/device")
simulator=$(xcrun simctl create "LensBridge media test $$" "$device" "$runtime")
xcrun simctl bootstatus "$simulator" -b
xcodebuild test -scheme LensBridgeMediaSample -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$work/DerivedData" -parallel-testing-enabled NO -resultBundlePath "$work/tests.xcresult"
xcrun xcresulttool get test-results summary --path "$work/tests.xcresult" > "$work/summary.json"
python3 - "$work/summary.json" "$work/runtimes.json" "$runtime" <<'PY'
import json, sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
print(json.dumps(summary, indent=2))
runtime = next(r for r in json.loads(Path(sys.argv[2]).read_text())["runtimes"] if r["identifier"] == sys.argv[3])
version = tuple(int(n) for n in runtime["version"].split(".")[:2])
expected_skips = int(version < (17, 4))
if (summary.get("passedTests", 0) < 10 - expected_skips or summary.get("failedTests") != 0
        or summary.get("skippedTests") != expected_skips):
    sys.exit("Unexpected native media test results for " + runtime["name"])
PY
if [[ -n "${MEDIA_SAMPLE_ARTIFACT_DIR:-}" ]]; then
    name=LensBridgeMediaSampleTests
    product="$work/DerivedData/Build/Products/Debug-iphonesimulator/$name.xctest/$name"
    xcrun vtool -show-build "$product" | grep -E 'platform[[:space:]]+IOSSIMULATOR'
    mkdir -p "$MEDIA_SAMPLE_ARTIFACT_DIR"
    cp "$product" "$MEDIA_SAMPLE_ARTIFACT_DIR/$name"
    (cd "$MEDIA_SAMPLE_ARTIFACT_DIR" && shasum -a 256 "$name" > SHA256SUMS)
fi
