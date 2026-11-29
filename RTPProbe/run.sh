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
app="$work/ReceiverProbe.app"
mkdir -p "$app/Frameworks"
ditto "$slice/LiveKitWebRTC.framework" "$app/Frameworks/LiveKitWebRTC.framework"
xcrun --sdk iphonesimulator clang -fobjc-arc -fmodules -Wall -Werror=protocol \
    -isysroot "$sdk" -target "$arch-apple-ios16.0-simulator" -F "$slice" \
    "$dir/ReceiverProbe.m" -framework Foundation -framework CoreVideo -framework UIKit -framework LiveKitWebRTC \
    -Xlinker -rpath -Xlinker '@executable_path/Frameworks' -o "$app/ReceiverProbe"
python3 - "$app/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as output:
    plistlib.dump(dict(CFBundleExecutable="ReceiverProbe", CFBundleIdentifier="org.example.rtp-receiver-probe",
        CFBundleName="ReceiverProbe", CFBundlePackageType="APPL", CFBundleShortVersionString="1.0",
        CFBundleVersion="1", CFBundleSupportedPlatforms=["iPhoneSimulator"], UIDeviceFamily=[1],
        LSRequiresIPhoneOS=True, MinimumOSVersion="16.0", UILaunchScreen={},
        NSLocalNetworkUsageDescription="Exchange synthetic video between two peers on this simulator."), output)
PY
codesign --force --sign - "$app/Frameworks/LiveKitWebRTC.framework"
codesign --force --sign - "$app"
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
mkdir -p "$RUNNER_TEMP/receiver-results"
printf 'iPhone 13\n%s\n%s\nLiveKitWebRTC %s\n' "$runtime" "$arch" "$version" > "$RUNNER_TEMP/receiver-results/environment.txt"
xcodebuild -version >> "$RUNNER_TEMP/receiver-results/environment.txt"
xcrun simctl install "$sim" "$app"
bundle=org.example.rtp-receiver-probe
container=$(xcrun simctl get_app_container "$sim" "$bundle" data)
xcrun simctl launch "$sim" "$bundle"
for i in {1..150}; do
    if [[ -f "$container/Documents/metrics.json" || -f "$container/Documents/failure.json" ]]; then break; fi
    sleep 1
done
for name in environment crop-range media-before receiver-identity media-after metrics failure; do
    if [[ -f "$container/Documents/$name.json" ]]; then
        cp "$container/Documents/$name.json" "$RUNNER_TEMP/receiver-results/"
        python3 -m json.tool "$container/Documents/$name.json"
    fi
done
test -f "$RUNNER_TEMP/receiver-results/metrics.json"
