#!/bin/zsh
# Builds Watch Folders.app next to this script. Only needs the Command Line Tools.
#   ./build.sh         run the tests, then build Watch Folders.app
#   ./build.sh test    run the tests only
#   ./build.sh dmg     build, then .build/WatchFolders.dmg (app + Applications shortcut) for a GitHub release
set -e
cd "${0:A:h}"

mkdir -p .build
swiftc -O Sources/Core.swift Sources/Updater.swift Sources/Installer.swift tests/main.swift -o .build/tests
.build/tests
[[ "$1" == "test" ]] && exit 0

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
cp Info.plist "$app/Contents/Info.plist"
swiftc -O -parse-as-library -target arm64-apple-macos13.0 \
    Sources/Core.swift Sources/App.swift Sources/MenuBar.swift Sources/Updater.swift Sources/Installer.swift \
    -o "$app/Contents/MacOS/WatchFolders"

# Signed with a Developer ID Application certificate when there is one: installed copies only accept
# updates signed by the same team (UpdateInstaller.team), and macOS keeps the app's folder
# permissions across versions. Ad hoc otherwise (fine for this Mac, can't publish updates).
SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | grep -m1 -o '"Developer ID Application: [^"]*"' | tr -d '"' || true)}"
if [[ -n "$SIGN_ID" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$app"
else
    codesign --force --sign - "$app"
fi
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
echo "Built $app $version, signed: ${SIGN_ID:-ad hoc}"

if [[ "$1" == "dmg" ]]; then
    dmg=.build/WatchFolders.dmg
    rm -rf .build/dmg "$dmg"
    mkdir .build/dmg
    ditto "$app" ".build/dmg/$app"
    ln -s /Applications .build/dmg/Applications
    hdiutil create -quiet -volname "Watch Folders" -srcfolder .build/dmg -fs HFS+ -format UDZO "$dmg"
    rm -rf .build/dmg
    # Notarized with the notarytool login saved under NOTARY_PROFILE. Once, in Terminal:
    #   xcrun notarytool store-credentials watchfolders-notary --apple-id <Apple ID> --team-id JB9DT624CU
    # Installed copies refuse an update macOS hasn't accepted, so only publish a notarized DMG.
    NOTARY_PROFILE="${NOTARY_PROFILE:-watchfolders-notary}"
    if [[ -z "$SIGN_ID" ]]; then
        echo "NOT NOTARIZED: needs a Developer ID Application certificate. Don't publish this DMG."
    elif xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        codesign --force --timestamp --sign "$SIGN_ID" "$dmg"
        xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$dmg"
        spctl -a -t open --context context:primary-signature -v "$dmg"
    else
        echo "NOT NOTARIZED: no notarytool login saved as \"$NOTARY_PROFILE\". Don't publish this DMG."
    fi
    echo "Built $dmg (v$version)"
fi
