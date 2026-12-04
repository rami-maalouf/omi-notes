#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
destination="$PWD/modules/apple/Opus.xcframework"
if [[ -d "$destination" ]]; then
  exit 0
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
curl --fail --silent --show-error --location https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz -o "$work/opus.tar.gz"
(cd "$work" && shasum -a 256 -c <<< '65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1  opus.tar.gz')
tar -xzf "$work/opus.tar.gz" -C "$work"
for platform in iphoneos iphonesimulator; do
  case "$platform" in
    iphoneos) arch=arm64 ;;
    iphonesimulator) arch="$(uname -m)" ;;
  esac
  cmake -S "$work/opus-1.5.2" -B "$work/$platform" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$platform" \
    -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
    -DCMAKE_BUILD_TYPE=Release -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF
  cmake --build "$work/$platform" --parallel
done
mkdir "$work/headers"
cp "$work/opus-1.5.2/include/"*.h "$work/headers/"
cat > "$work/headers/module.modulemap" <<'MODULE'
module COmiOpus [system] {
  header "opus.h"
  export *
}
MODULE
xcodebuild -create-xcframework -library "$work/iphoneos/libopus.a" -headers "$work/headers" \
  -library "$work/iphonesimulator/libopus.a" -headers "$work/headers" -output "$work/Opus.xcframework"
mv "$work/Opus.xcframework" "$destination"
