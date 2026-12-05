# Orbit for iOS

Native SwiftUI source browser for iOS 17 and later. The original source.json at the repository root is preserved.

## Features
- Browse, import and refresh AltStore-style HTTPS JSON sources.
- Search across sources, sort by release date and hide duplicate bundle IDs.
- Save favourite listings locally and inspect version history.
- Hand off authorized IPA installations using SideStore's documented sidestore://install URL.
- Open or share download links. Orbit does not sign, verify or redistribute IPA files.
- Cache source data on device; a failed refresh preserves cached listings.

The SideStore Community source is preconfigured. Other sources can be added manually. Not all source extensions are supported; gated Patreon listings are not handed off to a direct download. Only use sources you trust.

## Build
On macOS with Xcode and Homebrew:
    brew install xcodegen
    cd iOS
    bash branding/prepare-icon.sh
    xcodegen generate
    open Orbit.xcodeproj

Choose a simulator or configure your signing team for a device. For SideStore, an unsigned IPA can be assembled by building for a generic iOS device with CODE_SIGNING_ALLOWED=NO and zipping the built Orbit.app inside a Payload directory.

## App icon
The Home Screen icon uses the blue Orbit planet artwork, cropped and converted to an opaque 1024 × 1024 PNG during setup. The GitHub Actions build prepares the icon automatically.

## Status
0.1.0 is a development prototype. Compile and device verification are pending. It is not published to the App Store and does not include its own signing engine.
