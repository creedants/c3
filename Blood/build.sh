#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
target=${1:-native}
out="$PWD/.build/blood/$target"
mkdir -p "$out"
set --
case "$target" in
  native) ;;
  macos-arm64|ios-arm64|ios-sim-arm64) set -- --target "$target" ;;
  *) echo "Unsupported target $target" >&2; exit 2 ;;
esac
(cd Blood && blood build c3.decode --release --emit staticlib "$@" \
  --emit-header "$out/C3.h" -o "$out/libC3Blood.a")
echo 'module C3Blood { header "C3.h" export * }' > "$out/module.modulemap"
if [[ "$target" != native ]]; then
  case "$target" in
    macos-arm64) scheme=C3Mac; sdk=macosx ;;
    ios-arm64) scheme=C3IOS; sdk=iphoneos ;;
    ios-sim-arm64) scheme=C3IOS; sdk=iphonesimulator ;;
  esac
  xcodebuild -project C3.xcodeproj -scheme "$scheme" -configuration Release \
    -sdk "$sdk" -derivedDataPath "$out/DD" ARCHS=arm64 CODE_SIGNING_ALLOWED=NO \
    "OTHER_SWIFT_FLAGS=\$(inherited) -D C3_BLOOD -I \"$out\"" \
    "OTHER_LDFLAGS=\$(inherited) \"$out/libC3Blood.a\"" build
  nm "$out/DD/Build/Products/$(if [[ $sdk == macosx ]]; then echo Release/C3.app/Contents/MacOS; else echo Release-$sdk/C3.app; fi)/C3" | grep '_c3_decode$'
fi
