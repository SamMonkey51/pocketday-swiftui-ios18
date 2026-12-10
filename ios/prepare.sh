#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(pwd)"
for tool in go xcodegen pod xcodebuild xcrun; do
  command -v "$tool" >/dev/null || { echo "缺少构建工具 $tool" >&2; exit 1; }
done
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$root/Generated"
cat > "$stage/clang-ios" <<'SH'
#!/bin/sh
exec xcrun --sdk "$IOS_SDK" clang -isysroot "$SDKROOT" -target "$IOS_TARGET" "$@"
SH
chmod +x "$stage/clang-ios"
cd "$root/Signal"
build_slice() {
  local sdk="$1" arch="$2" triple="$3" dest="$stage/$1-$2"
  mkdir -p "$dest"
  # cgo's build cache must distinguish device arm64 and simulator arm64.
  IOS_SDK="$sdk" IOS_TARGET="$triple" CGO_ENABLED=1 GOOS=ios GOARCH="$arch" \
    SDKROOT="$(xcrun --sdk "$sdk" --show-sdk-path)" CC="\"$stage/clang-ios\"" \
    CGO_CFLAGS="-O2 -target $triple" CGO_LDFLAGS="-target $triple" \
    go build -buildvcs=false -trimpath -buildmode=c-archive -o "$dest/libVoiceSignal.a" .
}
build_slice iphoneos arm64 arm64-apple-ios18.0
build_slice iphonesimulator arm64 arm64-apple-ios18.0-simulator
build_slice iphonesimulator amd64 x86_64-apple-ios18.0-simulator
mkdir "$stage/simulator"
xcrun lipo -create "$stage/iphonesimulator-arm64/libVoiceSignal.a" "$stage/iphonesimulator-amd64/libVoiceSignal.a" -output "$stage/simulator/libVoiceSignal.a"
xcodebuild -create-xcframework -library "$stage/iphoneos-arm64/libVoiceSignal.a" -library "$stage/simulator/libVoiceSignal.a" -output "$stage/VoiceSignal.xcframework"
cd "$root"
# ditto preserves the bundle layout on repeat builds.
ditto "$stage/VoiceSignal.xcframework" Generated/VoiceSignal.xcframework
xcodegen generate
pod install
