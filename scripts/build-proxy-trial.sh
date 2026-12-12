#!/bin/bash
# Build a local proxy-only update after scripts/build.sh. Do not change
# system services or the running client. Never distribute a local bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
installed="/Applications/Clearline.app"
out="${CLEARLINE_OUTPUT_DIR:-$PWD/dist}"
release="$out/Clearline.app"
for bundle in "$installed" "$release"; do
  codesign --verify --deep --strict "$bundle"
  test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")" = org.clearline.client
done
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$installed/Contents/Info.plist")" = 15
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$release/Contents/Info.plist")" = 16
stage="$(mktemp -d "$out/proxy-trial.XXXXXX")"
app="$stage/Clearline.app"
ditto "$installed" "$app"
for arch in arm64 x86_64; do
  args=(--triple "$arch-apple-macosx13.0" --scratch-path "$PWD/.cache/swift-$arch" -c release)
  swift build "${args[@]}" --product Clearline -Xswiftc -DCLEARLINE_PROXY_TRIAL \
    -Xswiftc -file-prefix-map -Xswiftc "$PWD=/src/clearline" \
    -Xswiftc -file-prefix-map -Xswiftc "$HOME=/home/build" \
    -Xswiftc -debug-prefix-map -Xswiftc "$PWD=/src/clearline"
  cp "$(swift build "${args[@]}" --show-bin-path)/Clearline" "$stage/ui-$arch"
done
lipo -create "$stage/ui-arm64" "$stage/ui-x86_64" -output "$app/Contents/MacOS/Clearline"
strip -S "$app/Contents/MacOS/Clearline"
cp "$release/Contents/Helpers/clearline-core" "$app/Contents/Helpers/clearline-proxy-core"
cp "$release/Contents/Resources/ThirdPartyNotices.txt" "$app/Contents/Resources/"
cp "$release/Contents/Info.plist" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
for name in Helpers/clearline-core Helpers/ClearlineTunnelAgent Resources/ClearlineSystemTunnel.pkg; do
  cmp "$app/Contents/$name" "$installed/Contents/$name"
done
cmp "$app/Contents/Helpers/clearline-proxy-core" "$release/Contents/Helpers/clearline-core"
echo "$app"
