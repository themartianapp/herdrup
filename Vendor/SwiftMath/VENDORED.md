# SwiftMath (vendored)

- Upstream: https://github.com/mgriebling/SwiftMath, tag 1.8.0 (commit cd11ac420d1f064cea4b76378c82a9733d830da0). MIT (`LICENSE`).
- Copied: `Package.swift`, `LICENSE`, `Sources/SwiftMath`.
- Local changes:
  - `mathFonts.bundle` keeps only `latinmodern-math.otf`/`.plist` (GUST Font License, `GUST-FONT-LICENSE.txt`) plus the bundle's `LICENSE` and `OFL.txt`. Chat uses only Latin Modern (`font.math` in design/tokens.json); fonts load lazily by name, so the removed faces are never opened. Saves about 6.4 MB.
  - `Package.swift` drops the `SwiftMathTests` test target (tests not copied).
- Why vendored: the app is the only consumer. As a remote package listed only in project.yml, Xcode added its pin to the root `Package.resolved` while the HerdrKit package graph (root `Package.swift`) does not contain it, so the tracked lockfile changed on every build.
- Updating: copy the new tag's `Sources/SwiftMath`, `Package.swift` and `LICENSE`, then reapply the two changes above.
