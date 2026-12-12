# Install FreeTube on iPhone for free

This repository builds a native iOS app for iOS 17 and later. The GitHub Actions IPA is unsigned, so it must be signed for your iPhone before iOS will install it. AltStore Classic can sign it with a regular Apple Account at no developer-program cost. Free signing expires after seven days; AltStore can refresh it while AltServer is running on the same Wi-Fi network. This can be used indefinitely without paying, but the refresh requirement remains.

## 1. Install AltStore using Windows ARM64

AltServer 1.8 added official Windows on ARM support. Follow [AltStore's Windows installation guide](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows):

1. Install iTunes and iCloud using the installers linked by AltStore (downloaded directly from Apple, not the Microsoft Store).
2. Download AltServer from [altstore.io](https://altstore.io/), extract it, and run `Setup.exe`.
3. Run AltServer as administrator. Connect the iPhone by USB, unlock it, and tap **Trust** if asked.
4. In iTunes, enable Wi-Fi sync for the iPhone. From the AltServer tray icon, choose **Install AltStore** and select the iPhone.
5. Sign in with your Apple Account when AltServer requests it. AltStore says the credentials are sent to Apple. Never send the password or verification code to anyone else or put them in GitHub or this repository.
6. On iPhone, open **Settings → Privacy & Security → Developer Mode** and enable it if iOS requires it. Follow the device restart and confirmation prompts.

## 2. Download and import the IPA

1. On the PC, download the latest successful **iOS build** artifact from [GitHub Actions](https://github.com/jrajra1937-nobrain/freetube/actions/workflows/ios-build.yml). The artifact is a ZIP containing the unsigned `.ipa` and build logs. Extract it on Windows.
2. Copy the `.ipa` into iCloud Drive (for example through [iCloud.com/Drive](https://www.icloud.com/iclouddrive/)) so it appears in the iPhone **Files** app.
3. On iPhone, open AltStore → **My Apps** → **+**, choose the `.ipa` in Files, and leave the phone connected to the same Wi-Fi as the PC running AltServer until the install completes.
4. Open FreeTube. If iOS asks to trust the developer, follow its Settings prompt. Test playback with content you can access normally.

AltStore installs `.ipa` files using its [sideloading flow](https://faq.altstore.io/about-us/press-kit). Apps signed with a free account stop opening when their seven-day signature expires. Keep AltServer running on the PC and the iPhone on the same Wi-Fi so AltStore can refresh the app; otherwise use **Refresh All** before expiry. AltStore's [getting-started guide](https://faq.altstore.io/altstore-classic/your-altstore) also documents the free-account app limits.

## Current build

The latest verified device build in this repository is commit `7114ffedd7838f67777009bc3359da3b32aad5d8`, from [CI run #19](https://github.com/jrajra1937-nobrain/freetube/actions/runs/47235179959). Its IPA artifact [expires 2026-12-18](https://github.com/jrajra1937-nobrain/freetube/actions/runs/47235179959/artifacts/15789641108), so download it before then. Keep a copy of the IPA; future builds are available in the Actions workflow page.

The app has built and its three playback-resolver tests passed in CI. A physical iPhone install and playback have not been verified from this workspace. The user must complete the iPhone trust, Apple Account sign-in, and installation prompts on their own device. Do not upload signing credentials or certificates to CI.

## References

- [AltStore: Windows installation](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows)
- [AltStore: AltServer and refreshes](https://faq.altstore.io/altstore-classic/altserver)
- [AltStore: app expiration and limits](https://faq.altstore.io/altstore-classic/your-altstore)
- [AltStore: Windows on ARM announcement](https://bsky.app/profile/altstore.io/post/3mviuzdvbgc2q)
- [Apple: developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/)
