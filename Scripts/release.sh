#!/bin/sh
set -eu

# Notarize a built DMG, sign it for Sparkle, update appcast.xml, and publish a
# GitHub Release in this repository (elyager/bunuvi).
#
# Usage:
#   sh Scripts/release.sh [--beta] [--skip-notarize] [--dry-run]

beta=0
skip_notarize=0
dry_run=0

for arg in "$@"; do
    case "$arg" in
        --beta) beta=1 ;;
        --skip-notarize) skip_notarize=1 ;;
        --dry-run) dry_run=1 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
plist="$root/Resources/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
min_os=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")
dmg="$root/output/dmg/Bunuvi-$version-arm64.dmg"
tag="v$version"
repo="elyager/bunuvi"
appcast="$root/appcast.xml"
sign_update="$root/.build/xcode-packages/artifacts/sparkle/Sparkle/bin/sign_update"

if [ ! -f "$dmg" ]; then
    echo "Missing DMG: $dmg" >&2
    echo 'Run `make dmg RELEASE_SIGNING_IDENTITY="Developer ID Application: ..."` first.' >&2
    exit 1
fi

if [ ! -x "$sign_update" ]; then
    echo "Missing Sparkle sign_update tool at $sign_update" >&2
    exit 1
fi

if [ "$skip_notarize" -eq 0 ] && [ "$dry_run" -eq 0 ]; then
    if [ -n "${NOTARYTOOL_PROFILE:-}" ]; then
        xcrun notarytool submit "$dmg" --keychain-profile "$NOTARYTOOL_PROFILE" --wait
    elif command -v asc >/dev/null 2>&1; then
        asc notarization submit --file "$dmg" --wait
    else
        echo "Set NOTARYTOOL_PROFILE (xcrun notarytool store-credentials) or install asc to notarize." >&2
        exit 1
    fi
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
fi

sig_output=$("$sign_update" "$dmg")
ed_signature=$(printf '%s\n' "$sig_output" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')
file_length=$(printf '%s\n' "$sig_output" | sed -n 's/.*length="\([^"]*\)".*/\1/p')

if [ -z "$ed_signature" ] || [ -z "$file_length" ]; then
    echo "Failed to parse sign_update output: $sig_output" >&2
    exit 1
fi

download_url="https://github.com/$repo/releases/download/$tag/$(basename "$dmg")"
notes_url="https://github.com/$repo/releases/tag/$tag"

if [ "$dry_run" -eq 1 ]; then
    echo "Dry run complete:"
    echo "  Tag:          $tag (beta=$beta)"
    echo "  Build:        $build (min macOS $min_os)"
    echo "  DMG:          $dmg ($file_length bytes)"
    echo "  Download URL: $download_url"
    echo "  EdSignature:  $ed_signature"
    exit 0
fi

python3 - "$appcast" "$version" "$build" "$min_os" "$download_url" "$notes_url" "$ed_signature" "$file_length" "$beta" <<'PY'
import email.utils
import sys
import xml.etree.ElementTree as ET

appcast_path, version, build, min_os, download_url, notes_url, ed_sig, length, beta_flag = sys.argv[1:]
is_beta = beta_flag == "1"

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)

tree = ET.parse(appcast_path)
root = tree.getroot()
channel = root.find("channel")
if channel is None:
    raise SystemExit("Invalid appcast.xml: missing <channel>")

# Remove any previous item with the same build number so re-runs stay idempotent.
for existing in list(channel.findall("item")):
    existing_ver = existing.find(f"{{{SPARKLE_NS}}}version")
    if existing_ver is not None and (existing_ver.text or "").strip() == build:
        channel.remove(existing)

item = ET.Element("item")
ET.SubElement(item, "title").text = f"Version {version}"
ET.SubElement(item, "pubDate").text = email.utils.formatdate(usegmt=True)
ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build
ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = min_os
if is_beta:
    ET.SubElement(item, f"{{{SPARKLE_NS}}}channel").text = "beta"
ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = notes_url
ET.SubElement(
    item,
    "enclosure",
    {
        "url": download_url,
        f"{{{SPARKLE_NS}}}edSignature": ed_sig,
        "length": length,
        "type": "application/octet-stream",
    },
)

# Insert new item right after channel metadata (before older items).
insert_idx = len(channel)
for idx, child in enumerate(channel):
    if child.tag == "item":
        insert_idx = idx
        break
channel.insert(insert_idx, item)

ET.indent(tree, space="  ")
tree.write(appcast_path, encoding="utf-8", xml_declaration=True)
with open(appcast_path, "a", encoding="utf-8") as fh:
    fh.write("\n")
PY

if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
    gh release upload "$tag" "$dmg" --clobber --repo "$repo"
else
    if [ "$beta" -eq 1 ]; then
        gh release create "$tag" "$dmg" \
            --repo "$repo" \
            --title "Bunuvi $version" \
            --prerelease \
            --generate-notes
    else
        gh release create "$tag" "$dmg" \
            --repo "$repo" \
            --title "Bunuvi $version" \
            --generate-notes
    fi
fi

echo ""
echo "Published GitHub Release $tag and updated $appcast."
echo "Commit and push appcast.xml to main so Sparkle clients see the update:"
echo "  git add appcast.xml && git commit -m \"Update appcast for $version\" && git push"
