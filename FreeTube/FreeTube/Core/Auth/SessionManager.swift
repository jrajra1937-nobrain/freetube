import Foundation
import OSLog

/// Clears any legacy session state on launch and keeps the Personal Edition anonymous. Reacts to
/// expired-session signals by removing legacy data and flipping `AuthState.shared.status = .loggedOut`.
@available(iOS 17.0, *)
@MainActor
final class SessionManager {
    static let shared = SessionManager()

    private let store = CookieStore.shared
    private let client = YouTubeKitClient.shared
    private let log = AppLog(subsystem: "com.leshko.freetube", category: "SessionManager")

    private init() {}

    /// Call exactly once during `FreeTubeApp.init` or `RootView.onAppear`.
    func bootstrap() async {
        // Do not silently reuse legacy cookie-capture sessions. Account sign-in stays
        // disabled until a supported OAuth/API path replaces this mechanism.
        try? store.clear()
        client.clearAuthentication()
        AuthState.shared.status = .loggedOut
        log.info("[session] anonymous bootstrap")
        // Visitor data is needed for anonymous video requests too.
        await client.ensureVisitorData()
        log.info("[session] bootstrap: visitor data ensured")
    }

    func signOut() async throws {
        log.info("[session] signOut called")
        var keychainClearFailed = false
        do {
            try store.clear()
        } catch {
            keychainClearFailed = true
        }
        client.clearAuthentication()
        // Refresh the anonymous visitor token after clearing legacy state.
        await client.ensureVisitorData()
        // Remove account-derived subscription state from the local cache.
        SubscriptionRegistry.shared.clear()
        AuthState.shared.status = .loggedOut
        log.info("[session] in-memory sign-out completed")
        if keychainClearFailed {
            throw SessionManagerError.couldNotRemoveSavedSession
        }
    }

    /// Called by error-handling layer when 401-equivalent or `cookieExpired` is observed.
    func handleExpiredSession() async {
        log.error("[session] legacy session signal — clearing saved account state")
        do {
            try await signOut()
        } catch {
            // The in-memory session is already cleared; keep the failure generic and
            // avoid exposing Keychain details in logs.
            log.error("[session] saved session cleanup failed")
        }
    }
}

enum SessionManagerError: LocalizedError {
    case couldNotRemoveSavedSession

    var errorDescription: String? {
        "FreeTube signed out, but iOS could not remove the saved session. Restart the app and reset the session before using it again."
    }
}
