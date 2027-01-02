#!/bin/zsh
# Builds the app and the installer build/SatoshiMiner.dmg. Set SIGN_IDENTITY=... to sign with your own certificate.
set -euo pipefail
cd "${0:A:h}/.."
swift build -c release --product SatoshiMiner
binary="$(swift build -c release --show-bin-path)/SatoshiMiner"
# In a hidden folder: otherwise macOS lists the build copy as a second app.
app=".build/app/SatoshiMiner.app"
mkdir -p build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# The .icon format also fixes the colour for dark icons. macOS recolours a
# plain .icns there by itself and turned the orange black.
if ! log="$(xcrun actool Resources/AppIcon.icon --compile "$app/Contents/Resources" --app-icon AppIcon \
    --platform macosx --minimum-deployment-target 14.0 \
    --output-partial-info-plist .build/app/icon.plist --errors --warnings)"; then
    echo "Building the icon failed:\n$log" >&2
    exit 1
fi
cp -R Resources/*.lproj "$app/Contents/Resources/"
cp Sources/CSecp256k1/COPYING "$app/Contents/Resources/secp256k1-LICENSE.txt"
cp "$binary" "$app/Contents/MacOS/SatoshiMiner"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SatoshiMiner</string>
<key>CFBundleIdentifier</key><string>local.satoshiminer</string>
<key>CFBundleName</key><string>SatoshiMiner</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.7</string>
<key>CFBundleVersion</key><string>9</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Connects to the mining pool in your home network.</string>
</dict></plist>
PLIST
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
stage="$(mktemp -d)"
cp -R "$app" "$stage/"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -ov -volname SatoshiMiner -srcfolder "$stage" -format UDZO build/SatoshiMiner.dmg
rm -rf "$stage" "$app"
echo "Done: $PWD/build/SatoshiMiner.dmg"
