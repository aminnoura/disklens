#!/bin/zsh
# Builds DiskLens.app in the project root, for this Mac.
# release.sh sets APP, UNIVERSAL and SIGN_IDENTITY to build the version people download.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${APP:-DiskLens.app}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
FLAGS=(-c release)
if [[ -n "${UNIVERSAL:-}" ]]; then
  FLAGS+=(--arch arm64 --arch x86_64 --scratch-path .build/universal)
fi

swift build "${FLAGS[@]}"
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/DiskLens"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DiskLens"

# App icon (rendered once, then cached in .build).
ICON_PNG=".build/disklens-icon.png"
if [[ ! -f "$ICON_PNG" ]]; then
  swift scripts/make-icon.swift "$ICON_PNG"
fi
ICONSET=".build/DiskLens.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ICON_PNG" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/DiskLens.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>DiskLens</string>
  <key>CFBundleDisplayName</key><string>DiskLens</string>
  <key>CFBundleIdentifier</key><string>com.aminnoura.disklens</string>
  <key>CFBundleExecutable</key><string>DiskLens</string>
  <key>CFBundleIconFile</key><string>DiskLens</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --sign - "$APP"
else
  strip -x "$APP/Contents/MacOS/DiskLens"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
fi
echo "Built $(pwd)/$APP"
