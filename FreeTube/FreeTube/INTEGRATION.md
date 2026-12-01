# Project integration status

This document replaces the original scaffold checklist. Its old instructions to drag source folders into Xcode and add Swift packages were obsolete: the current project uses a filesystem-synchronized source group, and its Swift package dependencies are already declared in `FreeTube.xcodeproj` and pinned in `Package.resolved`.

## Current project

- Native SwiftUI iOS app; deployment target is iOS 17.0.
- Open `FreeTube.xcodeproj` in Xcode and select the `FreeTube` scheme. Xcode includes files under the synchronized `FreeTube/FreeTube` source folder automatically.
- The GitHub Actions workflow resolves package dependencies and builds unsigned simulator and device variants. The device build still needs a legitimate signing step before installation.
- Google sign-in and account operations are disabled. They must not be re-enabled through embedded sign-in or captured session cookies; any replacement must use an officially supported, reviewed authentication and API flow.
- Playback and downloads depend on service responses and content permissions. The app must not try alternate clients or paths to evade age, account, or other access controls.

## Work still required

- The repository has no app-owned XCTest target yet. CI reports this as skipped, not as passing tests.
- Commit `bc79ce09d14bc87626afaf971cc5cd5354079e2f` compiled successfully for simulator and device ARM64 in GitHub Actions run [46578937381](https://github.com/jrajra1937-nobrain/freetube/actions/runs/46578937381). That run also packaged an unsigned IPA. A signed install and testing on an iPhone 13 have not been established.
- The screens and services still contain intentionally unavailable account actions and unfinished interface work. See `README.md`, `docs/PROGRESS.md`, `docs/SECURITY.md`, and `docs/TESTING.md` for the current scope and evidence.

Do not follow the deleted scaffold steps from this file's earlier version; they described a different project state.

