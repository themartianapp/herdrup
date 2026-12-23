# Hammer 2.3.7 (trial)

From https://github.com/lyft/Hammer, tag 2.3.7 (`a1c12b16232513768db22186dbe3281fb088554a`).

Only `Sources/Hammer` (without its Info.plist), LICENSE and NOTICE are copied, sources unchanged;
`Package.swift` is cut down to that one library. Vendored because a remote package would add a pin
to the root `Package.resolved`, which Xcode and SwiftPM then disagree over.

Linked to the `HerdrInAppTests` bundle only. It uses private APIs: never link it to the app.
