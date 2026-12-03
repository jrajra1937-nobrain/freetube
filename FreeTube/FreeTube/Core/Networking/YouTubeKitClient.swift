import Foundation
import OSLog
import YouTubeKit

/// Holds the single anonymous `YouTubeModel` instance the rest of the app talks to. Legacy cookies
/// are removed at startup and this client exposes no API that can add cookies to requests.
///
/// Per CLAUDE.md §6: `YouTubeKit` must not be imported anywhere outside `Core/Networking/`. Domain
/// types (Video, Channel, …) are mapped from YouTubeKit response types inside the services that
/// own each response.
nonisolated final class YouTubeKitClient: @unchecked Sendable {
    static let shared = YouTubeKitClient()

    /// Default iOS-client model. Stream URLs are used only when the service returns playable media.
    let model = YouTubeModel()

    private let log = AppLog(subsystem: "com.leshko.freetube", category: "YouTubeKitClient")

    /// Clears legacy authentication state and the cached visitor token. Called during anonymous
    /// bootstrap and sign-out so an older Keychain item can never be reused by this app.
    func clearAuthentication() {
        model.cookies = ""
        model.alwaysUseCookies = false
        model.visitorData = ""
    }

    /// Drops the cached visitor token so the next anonymous request fetches a fresh one.
    func clearVisitorData() { model.visitorData = "" }

    /// `VideoInfosResponse` requires a `visitorData` token. YouTubeKit doesn't fetch one for you;
    /// the canonical way to obtain it (per `YouTubeModel.visitorData` docs) is to run a `SearchResponse`
    /// first and pull `visitorData` out of the response. We do that once at app bootstrap and stash
    /// the token on the shared model so subsequent video requests auto-inject it.
    func ensureVisitorData() async {
        guard model.visitorData.isEmpty else { return }
        do {
            let response = try await SearchResponse.sendThrowingRequest(
                youtubeModel: model,
                data: [.query: "music"]
            )
            if let visitorData = response.visitorData, !visitorData.isEmpty {
                model.visitorData = visitorData
                log.info("Visitor data bootstrapped")
            } else {
                log.error("SearchResponse returned no visitorData")
            }
        } catch {
            log.error("Visitor-data bootstrap failed: \(String(describing: error), privacy: .private)")
        }
    }
}
