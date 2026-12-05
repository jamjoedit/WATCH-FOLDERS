#!/bin/zsh
# Builds Watch Folders.app next to this script. Only needs the Command Line Tools.
set -e
cd "${0:A:h}"

mkdir -p .build
swiftc -O Sources/Core.swift tests/main.swift -o .build/tests
.build/tests

# App icon (only drawn once; delete Resources/AppIcon.icns to redraw it)
if [[ ! -f Resources/AppIcon.icns ]]; then
    mkdir -p Resources .build/AppIcon.iconset
    swift tools/make_icon.swift .build/icon.png
    for s in 16 32 128 256 512; do
        sips -z $s $s .build/icon.png --out .build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
        sips -z $((s*2)) $((s*2)) .build/icon.png --out .build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
    done
    iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns
fi

app="Watch Folders.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
    Sources/Core.swift Sources/App.swift Sources/MenuBar.swift -o "$app/Contents/MacOS/WatchFolders"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Watch Folders</string>
    <key>CFBundleIdentifier</key><string>local.dit.watchfolders</string>
    <key>CFBundleExecutable</key><string>WatchFolders</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1.0</string>
    <key>NSHumanReadableCopyright</key><string>Developed by Joe Jamieson</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$app"
echo "Built $app"
