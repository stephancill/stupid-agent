#!/usr/bin/env bash
# Builds the llama.cpp XCFramework the app links (Package.swift's `llama` binary target): iOS devices and the
# iOS simulator, without debug symbols, zipped for a GitHub release. llama.cpp's own release XCFramework has no
# simulator slice, and stupid-app refuses a binary target without a slice for the platform it builds.
#
# The device slice is built for ARMv8.2 with FP16 and dot product (A13 and later; the app keeps the on-device model
# off other iPhones). llama.cpp's script builds it for generic arm64, without dot product, which made its CPU path,
# the one the Action Button uses in the background, too slow to answer within iOS's background time.
#
# Needs Xcode, CMake and git. Usage: scripts/build-llama-xcframework.sh [tag] [output-dir]
# Then attach the zip to a release named llama-<tag> on this repo and put its URL and the printed checksum in
# Package.swift.
set -euo pipefail

tag="${1:-b12774}"
out="$(cd "${2:-.}" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git clone --quiet --depth 1 --branch "$tag" https://github.com/ggml-org/llama.cpp.git "$work/llama.cpp"
# The device build only (anchored on its sysroot): the simulator slice also builds x86_64, and its arm64 default
# target, Apple silicon, already has dot product.
sed -i '' 's|-DCMAKE_OSX_SYSROOT=iphoneos \\|-DCMAKE_OSX_SYSROOT=iphoneos -DGGML_CPU_ARM_ARCH="${DEVICE_CPU_ARCH:-armv8.2-a+fp16+dotprod}" \\|' "$work/llama.cpp/build-xcframework.sh"
[ "$(grep -c 'GGML_CPU_ARM_ARCH' "$work/llama.cpp/build-xcframework.sh")" = 1 ] || { echo "couldn't set the device CPU architecture" >&2; exit 1; }
(cd "$work/llama.cpp" && ./build-xcframework.sh ios-sim ios-device)

framework="$work/llama.cpp/build-apple/llama.xcframework"
# Debug symbols are most of its size (about 260 MB with them, 42 MB without).
rm -rf "$framework"/*/dSYMs
count=$(plutil -extract AvailableLibraries raw "$framework/Info.plist")
for ((i = 0; i < count; i++)); do
    plutil -remove "AvailableLibraries.$i.DebugSymbolsPath" "$framework/Info.plist" 2>/dev/null || true
done

zip="$out/llama-$tag-ios-dotprod.xcframework.zip"
rm -f "$zip"
(cd "$(dirname "$framework")" && ditto -c -k --sequesterRsrc --keepParent llama.xcframework "$zip")
echo "$zip"
echo "checksum: $(swift package compute-checksum "$zip")"
