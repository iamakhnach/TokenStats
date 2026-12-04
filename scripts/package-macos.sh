#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
output="${1:-$root/dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
staging="$(mktemp -d "$output/.tokenstats.XXXXXX")"
trap 'rm -rf -- "$staging"' EXIT

swift build --configuration release --product TokenStats
products="$(swift build --configuration release --show-bin-path)"
case "$(uname -m)" in
  arm64) other="x86_64" ;;
  x86_64) other="arm64" ;;
  *) exit 1 ;;
esac
scratch=".build/$other"
[[ "$other" == "x86_64" ]] && scratch=".build/intel"
swift build --configuration release --product TokenStats --triple "$other-apple-macosx13.0" --scratch-path "$scratch"
other_products="$(swift build --configuration release --show-bin-path --triple "$other-apple-macosx13.0" --scratch-path "$scratch")"
app="$staging/TokenStats.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "$products/TokenStats" "$other_products/TokenStats" -output "$app/Contents/MacOS/TokenStats"
lipo "$app/Contents/MacOS/TokenStats" -verify_arch arm64 x86_64
for bundle in TokenStats_TokenStatsCore.bundle TokenStats_TokenStatsApp.bundle; do
  cp -R "$products/$bundle" "$app/Contents/Resources/"
done
iconset="$staging/TokenStats.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" Assets/TokenStats.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" Assets/TokenStats.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/TokenStats.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>TokenStats</string>
  <key>CFBundleExecutable</key><string>TokenStats</string>
  <key>CFBundleIdentifier</key><string>local.tokenstats.app</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>TokenStats</string>
  <key>CFBundleIconFile</key><string>TokenStats</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.5.10</string>
  <key>CFBundleVersion</key><string>15</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict --verbose=2 "$app"
ditto -c -k --norsrc --keepParent "$app" "$staging/TokenStats-macOS-universal.zip"
mv -f "$staging/TokenStats-macOS-universal.zip" "$output/"
printf '%s\n' "$output/TokenStats-macOS-universal.zip"
