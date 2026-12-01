# Project progress

Updated: 2026-12-01

## Overall: 35% (baseline CI is green; focused tests and privacy/design integration added, awaiting CI)

The user-specified weighted milestones are based on completed evidence. The design file is complete, with its accent color now applied in SwiftUI; full screen-by-screen integration is still in progress. Repository and security audits remain partial. GitHub Actions run `46580639818` passed on commit `16a50976b3c35f36b5050caee64b578e5dfb3210`, building simulator/device ARM64 targets and packaging an unsigned IPA. This turn adds an XCTest target and three focused resolver tests; the new CI result is pending. No signed iPhone installation or media validation is claimed.

| Milestone | Weight | Status | Evidence |
|---|---:|---|---|
| Repository audit | 10% | In progress | Baseline, project, auth, player, persistence, packages, and workflow reviewed; runtime and supply-chain review remains |
| Compilation | 15% | Complete | GitHub Actions run `46580639818` passed package resolution and Release simulator/device ARM64 builds on `macos-26` / Xcode 26.2 |
| iPhone installation | 15% | Not started | No signed IPA or physical device access |
| Player validation | 15% | Source only | AVFoundation components found; no iPhone runtime tests |
| Authentication/security | 10% | In progress | Credential capture removed, private log fields redacted, unused Keychain package removed, and YouTubeKit revision pinned; broader source/runtime audit remains |
| Design Figma | 10% | Complete | Connected Figma file contains 14 iPhone frames, editable color/layout variables, reusable components, and loading/empty/error/success states |
| SwiftUI integration | 15% | In progress | Figma accent color applied; account-only controls explain their unavailable state; full layout integration remains |
| Tests and delivery | 10% | In progress | Three mocked playback resolver tests added; simulator/device signing and installation remain |

## Completed this turn

- Confirmed the repository is a SwiftUI iOS project with iOS 17 deployment target and inspected its branches, README, CI, project, security changes, and outstanding work.
- Fixed the SwiftUI `Section` initializer compile error in `SettingsScreen.swift` and replaced stale scaffold instructions in `FreeTube/FreeTube/INTEGRATION.md`.
- Pushed commit `bc79ce09d14bc87626afaf971cc5cd5354079e2f` to `dev/personal-edition`.
- GitHub Actions run `46578937381` passed package resolution, simulator build, device ARM64 build, and unsigned IPA packaging/upload on Xcode 26.2.
- Updated the app's About copy so it no longer describes the disabled cookie sign-in as active.
- Added an app-hosted XCTest target and tests for playback cache hits, download calls, and error propagation.
- Connected the Figma accent token to the iOS accent asset and channel action styling.
- Wired video detail sharing and downloads; account-only actions and comment replies now explain why sign-in-dependent changes are unavailable.
- Removed the unused KeychainAccess package, pinned YouTubeKit to its resolved revision, and redacted private identifiers, paths, and error detail from OSLog fields.

## Outstanding

- Complete source-level audit of dependencies, licensing, security, update behavior, and remaining log fields.
- Integrate the remaining Figma screen layouts and states into SwiftUI.
- Expand XCTest coverage beyond the initial three resolver cases.
- Resolve or remove the unused background-download scaffold; account-only writes need an officially supported sign-in flow.
- Keep account features disabled until an official OAuth/API implementation is available and reviewed.
- Verify current official sideload, Windows ARM64 and Apple free-signing requirements before installation.
- Validate media behavior on the actual iPhone 13.

## Changed files

- `.github/workflows/ios-build.yml`
- `AGENTS.md`
- `FreeTube/FreeTube/Features/Settings/SettingsScreen.swift`
- `FreeTube/FreeTube/INTEGRATION.md`
- `docs/ARCHITECTURE.md`
- `docs/INSTALLATION.md`
- `docs/SECURITY.md`
- `docs/FIGMA.md`
- `docs/TESTING.md`
- `docs/MAINTENANCE.md`
- `README.md`
- `CHANGELOG.md`
- `docs/PROGRESS.md`

## Test/build results

- `git clone`: completed.
- Local `xcodebuild`: unavailable on this Windows workspace.
- GitHub Actions run `46580639818`: passed package resolution, simulator Release build, device ARM64 Release build, and unsigned IPA packaging/upload on commit `16a50976b3c35f36b5050caee64b578e5dfb3210`.
- Current branch adds three mocked XCTest cases; their first CI execution is pending.
- The earlier run `44776450632` failed in `SettingsScreen.swift` on the Diagnostics `Section` initializer; the issue was fixed in `bc79ce0` and the succeeding run passed.
- `git diff --check`: passed for the implementation commit.
- TLS verification bypass removed from yt-dlp calls; the embedded runtime's trusted CA behavior remains unverified on an iPhone.
- Source-level scan confirms the custom `formats=missing_pot`, alternate TV player, and direct YouTubeKit fallback symbols are absent from Swift code.

## User actions eventually needed

- Download the unsigned IPA from GitHub Actions run `46578937381` if needed; it must be signed legitimately before installation.
- Perform Apple account sign-in, sideload authorization, and physical iPhone validation.

