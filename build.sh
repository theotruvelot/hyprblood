#!/bin/sh
# Builds build/Hyprblood.app.
# macOS ties the Accessibility permission to the signature. Without a certificate every build counts
# as a new app, so you grant it again; set HYPRBLOOD_SIGN to a signing identity to avoid that.
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
app=build/Hyprblood.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
blood build hyprblood.main -o "$app/Contents/MacOS/hyprblood"
cp hyprblood.conf mac/Hyprblood.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>fr.hyprblood.app</string>
  <key>CFBundleName</key><string>Hyprblood</string>
  <key>CFBundleExecutable</key><string>hyprblood</string>
  <key>CFBundleIconFile</key><string>Hyprblood</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign "${HYPRBLOOD_SIGN:--}" "$app"
echo "built $app"
