# Project progress

Updated: 2026-12-03

## Overall: 40% (tests, simulator/device builds, and unsigned IPA verified in GitHub Actions; physical installation and full design integration remain)

The weighted estimate is a progress marker, not a claim that the app is ready for installation. Latest validation is GitHub Actions run [#18](https://github.com/jrajra1937-nobrain/freetube/actions/runs/47232445885) on commit `e9a68f26c3fc2fee36ab732bf80f8cdf331a2a58`: all three playback-resolver tests passed, followed by Release builds for iOS Simulator and device ARM64 and unsigned IPA packaging on macOS 15 / Xcode 26.2. The app has not been signed, installed on an iPhone, or tested with real media on the user's iPhone 13.

| Milestone | Weight | Status | Evidence |
|---|---:|---|---|
| Repository audit | 10% | In progress | Baseline, project, auth, player, persistence, packages, and workflow reviewed; runtime and supply-chain review remains |
| Compilation | 15% | Complete | GitHub Actions run #18 passed package resolution and Release simulator/device ARM64 builds on `macos-15` / Xcode 26.2 |
| iPhone installation | 15% | Waiting on owner/device | No Apple signing credentials or iPhone available to this workspace; unsigned IPA only |
| Player validation | 15% | Source only | AVFoundation components found; no iPhone runtime tests |
| Authentication/security | 10% | In progress | Credential capture removed, private log fields redacted, unused background-task scaffold and Keychain package removed, and YouTubeKit revision pinned; broader source/runtime audit remains |
| Design Figma | 10% | Complete | Connected Figma file contains 14 iPhone frames, editable color/layout variables, reusable components, and loading/empty/error/success states |
| SwiftUI integration | 15% | In progress | Accent color, unavailable account-action states, video detail actions, and system/light/dark appearance are wired; full layout integration remains |
| Tests and delivery | 10% | In progress | Three mocked playback resolver tests pass in run #18; signing and installation remain |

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
- Removed the unused background-download coordinator, which scheduled empty processing tasks but never transferred completed files to the app's library. Downloads use the app process and do not resume after the app is terminated; background audio playback remains enabled.
- Corrected the XCTest product type and Xcode scheme. CI run #11 now discovers and runs the tests.
- Added the Figma settings appearance control and connected it to the app-wide color scheme.
- Removed the legacy YouTube cookie injection API and cookie-domain helper. App-owned channel fallback, HLS, and direct-download URL requests now explicitly disable cookie handling; startup/sign-out clear legacy cookies and visitor state.
- Updated account and empty-state copy to explain anonymous-only behavior. README and developer guidance now match anonymous-only requests and allowed playback paths.
- Prevented new pushes from cancelling in-progress CI, isolated stale queued runs, and moved CI to macOS 15 after macOS 26 runs stayed queued. Run #18 passed all three tests, both Release builds, and unsigned IPA upload; the workflow artifact is available for signing.

## Outstanding

- Finish review of JavaScript bridge boundaries, third-party client redirect/header scope, package licensing and update policy.
- Integrate the remaining Figma screen layouts and states into SwiftUI.
- Expand XCTest coverage beyond the initial three resolver cases.
- Account-only writes need an officially supported sign-in flow; keep them disabled until that design is available and reviewed.
- Review current sideload, Windows ARM64 and Apple signing requirements before installation.
- Validate media behavior on the actual iPhone 13.

## Changed files

- `.github/workflows/ios-build.yml`
- `AGENTS.md`
- `FreeTube/FreeTubeTests/PlaybackResolverTests.swift`
- `FreeTube/FreeTube.xcodeproj/project.pbxproj` and shared scheme
- `FreeTube/FreeTube/App/RootView.swift`
- `FreeTube/FreeTube/Features/Settings/SettingsScreen.swift`
- `FreeTube/FreeTube/Core/Models/UserPreferences.swift`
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
- GitHub Actions run #11 (`46589740390`) passed: 3 XCTest cases, iOS Simulator Release build, device ARM64 Release build, and unsigned IPA upload.
- The earlier run `44776450632` failed in `SettingsScreen.swift` on the Diagnostics `Section` initializer; the issue was fixed in `bc79ce0` and the succeeding run passed.
- Run #11 reports compiler warnings in existing concurrency isolation, deprecated API and third-party C headers; builds pass under the project Swift 5 setting, but warnings remain for a later Swift 6 cleanup.
- `git diff --check`: passed for the implementation commit.
- TLS verification bypass removed from yt-dlp calls; the embedded runtime's trusted CA behavior remains unverified on an iPhone.
- Source-level scan confirms the custom `formats=missing_pot`, alternate TV player, and direct YouTubeKit fallback symbols are absent from Swift code.

## User actions eventually needed

- Download the unsigned IPA from [GitHub Actions run #11](https://github.com/jrajra1937-nobrain/freetube/actions/runs/46589740390) if needed; it must be signed legitimately before installation.
- Perform Apple account sign-in, sideload authorization, and physical iPhone validation.

