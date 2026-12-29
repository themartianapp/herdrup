# TestFlight / App Store distribution lane (Herdrup)

How a signed build of the herdr iOS app (`com.jerryfane.herdr`, marketed **Herdrup**)
reaches TestFlight. The app is authored on Linux; the archive runs on a Mac, so the
lane is reviewable in-repo config + a workflow, not Xcode-UI state.

## Primary lane — headless GitHub Actions (no developer Mac)

`.github/workflows/testflight.yml` (GitHub Actions, macOS runner), on
`workflow_dispatch` or a `v*` tag:

- **Signs MANUALLY** from a distribution certificate + provisioning profile imported
  from the repo's `testflight` GitHub **Environment** into a throwaway keychain.
- Uses a **dedicated `Distribution` build configuration** (project.yml) so the manual
  profile is scoped to the Herdr **app target** and never touches the SwiftPM
  dependency targets (swift-crypto / swift-nio via Citadel) — libraries that "do not
  support provisioning profiles" and would otherwise fail the archive.
- Archives → exports → uploads → **verifies at the destination**: polls `/v1/builds`
  and requires the build to reach `READY_FOR_BETA_TESTING` / `IN_BETA_TESTING` (failing
  loudly on `FAILED` / `INVALID` / `MISSING_EXPORT_COMPLIANCE`), so a green run always
  means the build actually arrived — not just that the pipeline was green.
- **No developer Mac touches the signing material.** The Apple **Distribution
  certificate + provisioning profile are created on Linux** via `openssl` + the App
  Store Connect API key (the recipe the keephair seat proved). The team distribution
  cert is shared across the owner's apps; herdr's profile is `Herdrup App Store`
  against `com.jerryfane.herdr`.

**Environment secrets** (`testflight`, scoped to main + `v*` tags — a feature-branch
run cannot read them): `DIST_CERT_P12_BASE64`, `DIST_CERT_PASSWORD`,
`KEYCHAIN_PASSWORD`, `APPLE_TEAM_ID`, `APP_STORE_CONNECT_ISSUER_ID`,
`APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_P8_BASE64`, `PROVISIONING_PROFILE_BASE64`,
`PROVISIONING_PROFILE_NAME`.

## Signing config (project.yml)

- Base `DEVELOPMENT_TEAM: FXQ5Z9HHY6` + `CODE_SIGN_STYLE: Automatic` — **inert for the
  buildbox's iphonesimulator build** (the simulator is never code-signed).
- `Distribution` config (release-type): manual signing on the app target
  (`CODE_SIGN_STYLE: Manual`, `PROVISIONING_PROFILE_SPECIFIER: "Herdrup App Store"`,
  `CODE_SIGN_IDENTITY: "Apple Distribution"`). Used only by the CI archive.
- `Release` stays automatic — it belongs to the Mac fallback lane, not the CI.
- The share extension (`com.jerryfane.herdr.share`) uses its own manual distribution profile.
  The main app and share extension both require `group.com.jerryfane.herdr`; the owner
  registers and associates the group in Apple Developer before the first release. The
  profile helper enables the capability, replaces profiles missing that group, and checks
  the decoded profile entitlements before signing. Widgets and the notification service
  do not join this group.
- Both targets use the main app's existing Keychain access group
  `$(AppIdentifierPrefix)com.jerryfane.herdr`, preserving existing credential items.
  Only connection metadata moves to App Group defaults when the updated app first opens.
  The app and all three extensions take their version and build number from
  `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`. Both release scripts check
  the archived values before upload.

## Export compliance

`ITSAppUsesNonExemptEncryption = false` (project.yml). herdr uses only standard,
published encryption (AES/SSH via a standard library — no proprietary or custom crypto),
which qualifies for the standard mass-market exemption (EAR Category 5 Part 2) — the
declaration used by essentially every SSH client on the App Store. Owner-approved
determination, 2026-08-05. The stricter `true` value was tried first but requires a full
CCATS filing to upload (App Store Connect altool error 90592), disproportionate for
standard encryption of this kind.

**Confirmed for the public release.** This paragraph used to end by saying a public App
Store release "should confirm the self-classification paperwork with a compliance
specialist" — written when the app only shipped to TestFlight, and therefore stale from
the moment 1.0.3 reached the App Store on 2026-09-03. The owner has since confirmed the
self-classification for a public release (org directive 110552), which closes that
deferral. Being exact about what the confirmation is: it is the owner's own determination
as the responsible party. **No compliance specialist has reviewed it**, and nothing here
should be read as a specialist opinion. The declaration value is unchanged.

The CI verifier still fails loudly on `MISSING_EXPORT_COMPLIANCE` as a backstop. See
Apple's [export-compliance guidance](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations).

## Fallback — run on a Mac by hand

`scripts/testflight.sh` archives the **`Release`** config with **automatic** signing via
a Mac's signed-in Xcode account (`-allowProvisioningUpdates`) and exports/uploads through
that same account (no API key). Use it only when building on a Mac without the CI; it is
independent of the CI's `Distribution` config. `TESTFLIGHT_UPLOAD=1 scripts/testflight.sh`
uploads; a plain run is a signing dry-run.

## What the owner set up (one-time)

1. The App Store Connect **app record** for `com.jerryfane.herdr` (name Herdrup) —
   created in the ASC web UI, because Apple's API forbids app creation (POST /v1/apps →
   403; GET/UPDATE only).
2. The `testflight` environment **secrets** (the nine above; the private keys never
   transit a pane/transcript — written repo-to-repo).
3. (No per-build export-compliance answer is needed — `ITSAppUsesNonExemptEncryption =
   false` declares the standard-encryption exemption up front, so internal builds are
   testable on upload.)

The bundle id, the shared distribution certificate, and the `Herdrup App Store` profile
are created via the ASC API on Linux, not by hand.

The app embeds three extensions, each signed with its own App Store profile in the
`Distribution` configuration (project.yml), and each needs an explicit entry in the
export options' `provisioningProfiles` and the same `CFBundleVersion` as the app:

| Target | Bundle id | Profile |
|---|---|---|
| `HerdrWidgets` (Live Activity) | `com.jerryfane.herdr.widgets` | `Herdrup Widgets App Store` |
| `HerdrNotificationService` (question buttons, #483) | `com.jerryfane.herdr.notificationservice` | `Herdrup Notification Service App Store` |
| `HerdrShareExtension` (share sheet) | `com.jerryfane.herdr.share` | `Herdrup Share Extension App Store` |

The widget and notification service need no App Group. The share extension needs
the same App Group and keychain access group as the app. The profile helper
checks these requirements before signing.

## Verification

- Every change must keep the buildbox iphonesimulator build green at the exact head (the
  signing config is inert there).
- The full archive/export/upload + the destination check run on GitHub Actions from
  **main** (the environment secrets are gated to main + `v*` tags), so a run on main is
  the end-to-end gate.
