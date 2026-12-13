# Direct download & Sparkle releases

Bunuvi ships outside the Mac App Store as a Developer ID–signed, notarized DMG with Sparkle 2 updates hosted on GitHub Releases (`elyager/bunuvi`).

## One-time setup

1. Ensure `elyager/bunuvi` is public so Sparkle can fetch `appcast.xml` and DMG assets.
2. Install your `Developer ID Application` certificate in the login Keychain (`security find-identity -v -p codesigning`).
3. Configure notarization via `asc` (App Store Connect CLI) or `xcrun notarytool store-credentials "bunuvi-notary" ...` with `NOTARYTOOL_PROFILE=bunuvi-notary`.
4. Back up the Sparkle EdDSA private key (`generate_keys -x sparkle_private.key`) if releasing from another Mac (public key is embedded in `Resources/Info.plist` as `SUPublicEDKey`).

## Cutting a release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist` (versions containing `-`, e.g. `0.1.2-beta.1`, enable beta updates by default) and commit.
2. Build, sign, notarize, update `appcast.xml`, and publish:

```sh
# Beta prerelease
make release-beta RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"

# Stable release
make release RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"

# Optional: override auto-collected git commit bullets with a custom notes file
make release RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)" RELEASE_NOTES_FILE=notes.txt
```

3. Commit and push `appcast.xml` to `main`:

```sh
git add appcast.xml && git commit -m "Update appcast for $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)" && git push
```

## Local signed DMG (without publishing)

```sh
make dmg RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"
```

Outputs `output/dmg/Bunuvi-<version>-arm64.dmg` with `Sparkle.framework` and nested XPC services signed inside-out with hardened runtime and timestamp.
