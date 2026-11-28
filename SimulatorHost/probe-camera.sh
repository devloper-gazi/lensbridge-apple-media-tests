#!/usr/bin/env bash
set -euo pipefail
if [[ $# -ne 1 ]]; then
    echo 'Usage: probe-camera.sh <output-executable>' >&2
    exit 2
fi
dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
arch=$(uname -m)
case "$arch" in
    arm64|x86_64) ;;
    *) echo "Unsupported simulator architecture: $arch" >&2; exit 2 ;;
esac
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator clang -fobjc-arc -Wall -Wextra -Werror=unguarded-availability-new \
    -target "${arch}-apple-ios16.0-simulator" -isysroot "$sdk" "$dir/CameraDiscoveryProbe.m" \
    -framework Foundation -framework AVFoundation -o "$1"
codesign --force --sign - "$1"
xcrun vtool -show-build "$1" | grep -Eq '^[[:space:]]*platform[[:space:]]+IOSSIMULATOR[[:space:]]*$'
