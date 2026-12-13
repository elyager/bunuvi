#!/bin/sh
set -eu

# Notarize a built DMG, sign it for Sparkle, update appcast.xml, and publish a
# GitHub Release in this repository (elyager/bunuvi).
#
# Usage:
#   sh Scripts/release.sh [--beta] [--skip-notarize] [--dry-run] [--notes-file PATH]

beta=0
skip_notarize=0
dry_run=0
notes_file="${RELEASE_NOTES_FILE:-}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --beta) beta=1 ;;
        --skip-notarize) skip_notarize=1 ;;
        --dry-run) dry_run=1 ;;
        --notes-file)
            shift
            if [ "$#" -eq 0 ]; then
                echo "Missing argument for --notes-file" >&2
                exit 2
            fi
            notes_file="$1"
            ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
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

if [ -n "$notes_file" ] && [ ! -f "$notes_file" ]; then
    echo "Missing notes file: $notes_file" >&2
    exit 1
fi

release_notes_md=$(python3 - "$root" "$tag" "$version" "$notes_file" <<'PY'
import re
import subprocess
import sys

root, tag, version, notes_file = sys.argv[1:]

items = []
if notes_file:
    with open(notes_file, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            line = re.sub(r"^[-*•]\s+", "", line).strip()
            if line:
                items.append(line)
else:
    tags = subprocess.run(
        ["git", "-C", root, "tag", "--list", "v*", "--sort=-creatordate"],
        capture_output=True,
        text=True,
        check=False,
    ).stdout.splitlines()
    prev_tag = next((t.strip() for t in tags if t.strip() and t.strip() != tag), None)
    rev_range = f"{prev_tag}..HEAD" if prev_tag else "HEAD"
    subjects = subprocess.run(
        ["git", "-C", root, "log", "--no-merges", "--format=%s", rev_range],
        capture_output=True,
        text=True,
        check=False,
    ).stdout.splitlines()
    for subject in subjects:
        s = subject.strip()
        if not s or re.match(r"^Update appcast for\b", s, re.IGNORECASE):
            continue
        s = re.sub(r"^Release\s+v?[0-9][^:]*:\s*", "", s, flags=re.IGNORECASE).strip()
        if s:
            items.append(s[0].upper() + s[1:] if len(s) > 1 else s.upper())

if not items:
    items = [f"Version {version}"]

for item in items:
    print(f"- {item}")
PY
)

if [ "$dry_run" -eq 1 ]; then
    echo "Dry run complete:"
    echo "  Tag:          $tag (beta=$beta)"
    echo "  Build:        $build (min macOS $min_os)"
    echo "  DMG:          $dmg ($file_length bytes)"
    echo "  Download URL: $download_url"
    echo "  EdSignature:  $ed_signature"
    echo "  Notes:"
    printf '%s\n' "$release_notes_md" | sed 's/^/    /'
    exit 0
fi

python3 - "$appcast" "$version" "$build" "$min_os" "$download_url" "$notes_url" "$ed_signature" "$file_length" "$beta" "$release_notes_md" <<'PY'
import email.utils
import html
import re
import sys
import xml.etree.ElementTree as ET
from xml.sax.saxutils import unescape

appcast_path, version, build, min_os, download_url, notes_url, ed_sig, length, beta_flag, notes_md = sys.argv[1:]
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

bullet_lines = [
    re.sub(r"^[-*•]\s+", "", line.strip())
    for line in notes_md.splitlines()
    if line.strip()
]
description_html = "<ul>" + "".join(f"<li>{html.escape(line)}</li>" for line in bullet_lines) + "</ul>"

item = ET.Element("item")
ET.SubElement(item, "title").text = f"Version {version}"
ET.SubElement(item, "pubDate").text = email.utils.formatdate(usegmt=True)
ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build
ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = min_os
if is_beta:
    ET.SubElement(item, f"{{{SPARKLE_NS}}}channel").text = "beta"
ET.SubElement(item, f"{{{SPARKLE_NS}}}fullReleaseNotesLink").text = notes_url
ET.SubElement(item, "description").text = description_html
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
xml_text = ET.tostring(root, encoding="unicode")
xml_text = re.sub(
    r"<description>(.*?)</description>",
    lambda m: "<description><![CDATA[" + unescape(m.group(1)).replace("]]>", "]]]]><![CDATA[>") + "]]></description>",
    xml_text,
    flags=re.DOTALL,
)
with open(appcast_path, "w", encoding="utf-8") as fh:
    fh.write("<?xml version='1.0' encoding='utf-8'?>\n")
    fh.write(xml_text)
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
            --notes "$release_notes_md"
    else
        gh release create "$tag" "$dmg" \
            --repo "$repo" \
            --title "Bunuvi $version" \
            --notes "$release_notes_md"
    fi
fi

echo ""
echo "Published GitHub Release $tag and updated $appcast."
echo "Commit and push appcast.xml to main so Sparkle clients see the update:"
echo "  git add appcast.xml && git commit -m \"Update appcast for $version\" && git push"
