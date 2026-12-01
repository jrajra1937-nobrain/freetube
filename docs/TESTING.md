# Testing and validation

## Baseline inventory

The Personal Edition adds an app-hosted `FreeTubeTests` XCTest target and a shared `FreeTube` scheme. The initial focused tests cover cache hits, cache misses, priority/quality forwarding, and download-error propagation in `PlaybackResolver`. They use a mock download manager and do not make network or account requests.

## CI commands

The `.github/workflows/ios-build.yml` workflow runs on development-branch pushes and supports manual dispatch. It:

```sh
xcodebuild -list -json -project FreeTube/FreeTube.xcodeproj
xcodebuild -resolvePackageDependencies -project FreeTube/FreeTube.xcodeproj -scheme FreeTube
xcodebuild build -project FreeTube/FreeTube.xcodeproj -scheme FreeTube -configuration Release -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
xcodebuild build -project FreeTube/FreeTube.xcodeproj -scheme FreeTube -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

CI runs `xcodebuild test` on an iPhone 17 simulator before its Release builds. Build/test logs are artifacts.

## Required automated coverage

Remaining useful coverage includes search mapping and pagination, queue ordering and resume positions, download cancellation, audio interruption events, and UI loading/empty/error states using mocks. Do not introduce credential/cookie fixtures while sign-in is disabled.

Never put real cookies, account credentials, signed media URLs, or private user content in fixtures. Mock network responses and keep logs redacted.

## Device-only checks

A real iPhone is required to validate signed installation, PiP and background transitions, lock-screen controls, AirPods/Bluetooth reconnection, AirPlay, phone/audio interruptions, resume, and thermal/battery/data behavior. None of those checks has been executed yet.
