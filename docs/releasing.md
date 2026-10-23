# Direct download release

Run these commands from the project root. The release identity must name a
Developer ID Application certificate installed in your keychain. The DMG target
checks that an identity is explicitly supplied before building. It never uses the
local ad-hoc signing default for the distributed app. Notarization also requires
your own configured credentials.

`make dmg RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"` builds an Apple Silicon app and creates
`output/dmg/Bunuvi-0.1.1-arm64.dmg` (the filename follows the app version).
The app includes its native runtime and resource bundles; users need macOS 14+
and no developer tools. Speech models download on first use.
Packaging rejects non-system dynamic libraries and signs with hardened runtime
and a secure timestamp. The disk image includes an Applications shortcut.

Before sharing a newly built disk image, notarize and staple it:

```sh
make dmg RELEASE_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"
asc notarization submit --file output/dmg/Bunuvi-0.1.1-arm64.dmg --wait
xcrun stapler staple output/dmg/Bunuvi-0.1.1-arm64.dmg
xcrun stapler validate output/dmg/Bunuvi-0.1.1-arm64.dmg
spctl --assess --type open --context context:primary-signature --verbose=2 output/dmg/Bunuvi-0.1.1-arm64.dmg
```

Verify installation and dictation on a clean Mac before publishing the download.
Each rebuild replaces the DMG and requires notarization again. TestFlight and
Mac App Store distribution are deferred.
