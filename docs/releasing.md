# Direct download & Sparkle beta releases

Bunuvi is distributed outside the Mac App Store as a Developer ID–signed,
notarized DMG with automatic updates powered by **Sparkle 2** and GitHub
Releases in `elyager/bunuvi`.

## One-time setup

1. **Make `elyager/bunuvi` public** on GitHub so Sparkle clients can fetch
   `appcast.xml` and download DMG assets from GitHub Releases without
   authentication.
2. **Developer ID certificate**: ensure your `Developer ID Application`
   certificate is installed in the login Keychain
   (`security find-identity -v -p codesigning`).
3. **Notarization credentials**: configure either:
   - `asc` (App Store Connect CLI), or
   - `xcrun notarytool store-credentials "bunuvi-notary" ...` and export
     `NOTARYTOOL_PROFILE=bunuvi-notary`.
4. **Sparkle EdDSA key**: already generated in your login Keychain with public
   key embedded in `Resources/Info.plist` (`SUPublicEDKey`). Back up the
   private key (`generate_keys -x sparkle_private.key`) in a password manager
   if you plan to release from another Mac.

## Cutting a beta or stable release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in
   `Resources/Info.plist`:
   - Beta example: `0.1.2-beta.1` and build `3` (versions containing `-`
     automatically enable "Include beta updates" by default).
   - Stable example: `0.1.2` and build `4`.
2. Commit the version bump.
3. Build, sign, notarize, update `appcast.xml`, and publish the GitHub Release:

```sh
# Beta prerelease (adds <sparkle:channel>beta</sparkle:channel> and --prerelease)
make release-beta RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"

# Stable release (delivered to all users)
make release RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"
```

4. Commit and push the updated `appcast.xml` to `main` so Sparkle clients
   immediately see the new build:

```sh
git add appcast.xml && git commit -m "Update appcast for $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)" && git push
```

## Building a signed DMG locally (without publishing)

```sh
make dmg RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"
```

This creates `output/dmg/Bunuvi-<version>-arm64.dmg` with `Sparkle.framework`
and all nested XPC services signed inside-out with hardened runtime and a
secure timestamp.
