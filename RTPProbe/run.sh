#!/usr/bin/env bash
set -euo pipefail
dir=$(cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/webrtc-probe.XXXXXXXX")
sim=""
cleanup() {
    if [[ -n "$sim" ]]; then
        xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true
        xcrun simctl delete "$sim" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
version=150.7871.01
curl --fail --location --retry 2 --connect-timeout 15 --proto '=https' \
    "https://github.com/livekit/webrtc-xcframework/releases/download/$version/LiveKitWebRTC.xcframework.zip" -o "$work/framework.zip"
echo "75ba3e7d596bc1ebe35c22472491a3dab8ddc7d22a0281ccaaeb92f2b53fc659  $work/framework.zip" | shasum -a 256 --check
unzip -q "$work/framework.zip" '*/ios-arm64_x86_64-simulator/*' -d "$work"
slice=$(find "$work" -type d -name ios-arm64_x86_64-simulator)
test -d "$slice/LiveKitWebRTC.framework"
arch=$(uname -m)
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator clang -fobjc-arc -fmodules -Wall -Werror=protocol \
    -isysroot "$sdk" -target "$arch-apple-ios16.0-simulator" -F "$slice" \
    "$dir/ReceiverProbe.m" -framework Foundation -framework CoreVideo -framework LiveKitWebRTC \
    -Xlinker -rpath -Xlinker "$slice" -o "$work/ReceiverProbe"
codesign --force --sign - "$work/ReceiverProbe"
xcodebuild -version
xcrun simctl list -j runtimes > "$work/runtimes.json"
runtime=$(python3 - "$work/runtimes.json" "$(xcrun --sdk iphonesimulator --show-sdk-version)" <<'PY'
import json, sys
model = "com.apple.CoreSimulator.SimDeviceType.iPhone-13"
sdk = tuple(map(int, sys.argv[2].split(".")[:2]))
items = [(tuple(map(int, r["version"].split(".")[:2])), r["identifier"])
         for r in json.load(open(sys.argv[1]))["runtimes"]
         if r["isAvailable"] and ".iOS-" in r["identifier"] and
         any(d["identifier"] == model for d in r.get("supportedDeviceTypes", []))]
print(max(r for r in items if r[0] <= sdk)[1])
PY
)
sim=$(xcrun simctl create "Public WebRTC removal $$" com.apple.CoreSimulator.SimDeviceType.iPhone-13 "$runtime")
echo "iPhone 13 | $runtime | $arch | LiveKitWebRTC $version"
xcrun simctl bootstatus "$sim" -b
xcrun simctl spawn "$sim" "$work/ReceiverProbe" > "$work/metrics.json"
python3 -m json.tool "$work/metrics.json"
mkdir -p "$RUNNER_TEMP/receiver-results"
cp "$work/metrics.json" "$RUNNER_TEMP/receiver-results/"
printf 'iPhone 13\n%s\n%s\nLiveKitWebRTC %s\n' "$runtime" "$arch" "$version" > "$RUNNER_TEMP/receiver-results/environment.txt"
xcodebuild -version >> "$RUNNER_TEMP/receiver-results/environment.txt"
