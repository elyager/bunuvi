#!/bin/sh
set -eu

# Build a self-contained, Developer ID-signed drag-to-Applications disk image.
source_app=${1:?Usage: make-dmg.sh APP_BUNDLE RELEASE_SIGNING_IDENTITY}
identity=${2:?Missing Developer ID Application signing identity}
case "$identity" in
    "Developer ID Application: "?*) ;;
    *) echo 'A Developer ID Application identity is required for release packaging.' >&2; exit 1 ;;
esac
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source_app/Contents/Info.plist")
output="$root/output/dmg/Bunuvi-$version-arm64.dmg"
staging=$(mktemp -d "$root/.build/dmg-staging.XXXXXX")
trap 'rm -rf "$staging"' EXIT HUP INT TERM
chmod 755 "$staging"

ditto "$source_app" "$staging/Bunuvi.app"
app="$staging/Bunuvi.app"
binary="$app/Contents/MacOS/Bunuvi"
/usr/bin/strip -S -x "$binary"

mkdir -p "$app/Contents/Resources/ThirdPartyNotices"
for dependency in "$root"/.build/xcode-packages/checkouts/*; do
    for filename in LICENSE LICENSE.txt LICENSE.md COPYING; do
        if [ -f "$dependency/$filename" ]; then
            cp "$dependency/$filename" "$app/Contents/Resources/ThirdPartyNotices/$(basename "$dependency").txt"
            break
        fi
    done
done
if [ ! -f "$app/Contents/Resources/ThirdPartyNotices/Sparkle.txt" ] && [ -f "$root/.build/xcode-packages/artifacts/sparkle/Sparkle/LICENSE" ]; then
    cp -f "$root/.build/xcode-packages/artifacts/sparkle/Sparkle/LICENSE" "$app/Contents/Resources/ThirdPartyNotices/Sparkle.txt"
fi

# External libraries make a build dependent on the developer's machine.
external=$(/usr/bin/otool -L "$binary" | awk 'NR > 1 { print $1 }' | \
    awk '!/^\/System\/Library\// && !/^\/usr\/lib\// && !/^@rpath\/Sparkle\.framework\//')
if [ -n "$external" ]; then
    echo "Release still links external libraries:" >&2
    echo "$external" >&2
    exit 1
fi

sparkle="$app/Contents/Frameworks/Sparkle.framework"
if [ ! -d "$sparkle" ]; then
    echo "Missing bundled Sparkle.framework at $sparkle" >&2
    exit 1
fi

# Sign Sparkle's nested components inside-out with hardened runtime for notarization.
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle/Versions/B/XPCServices/Installer.xpc"
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle/Versions/B/XPCServices/Downloader.xpc"
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle/Versions/B/Autoupdate"
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle/Versions/B/Updater.xpc" 2>/dev/null || true
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle/Versions/B/Updater.app"
codesign --force --options runtime --timestamp --sign "$identity" "$sparkle"

codesign --force --options runtime --timestamp --entitlements "$root/Resources/Bunuvi.entitlements" --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ln -s /Applications "$staging/Applications"
mkdir -p "$(dirname "$output")"
hdiutil create -volname Bunuvi -srcfolder "$staging" -format UDZO -ov "$output"
codesign --force --timestamp --sign "$identity" "$output"
codesign --verify --verbose=2 "$output"
hdiutil verify "$output"
echo "Signed DMG: $output"
echo "Notarize this file, then staple its ticket before distributing it."
