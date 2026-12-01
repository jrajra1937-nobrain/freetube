import AVFoundation
import CoreMedia
import FFmpegSupport
import Foundation
import Network
import OSLog
import PythonKit
import SwiftData
import UIKit
import YoutubeDL

/// Runs every Python / yt-dlp call on a single dedicated background thread, off the main actor.
///
/// **The two failure modes this solves:**
/// 1. **Wrong-thread crash.** PythonKit + CPython assume only one thread touches the interpreter
///    — specifically, the same thread that ran `PythonSupport.initialize()`. A plain `actor` runs
///    its methods on its own cooperative-queue executor, where workers rotate between threads —
///    Python's `_PyInterpreterState_GET` crashes the moment it sees an unrecognized worker. We fix
///    this with a **custom `SerialExecutor`** backed by a serial `DispatchQueue`: GCD reuses the
///    same worker thread back-to-back for serial-queue jobs, so Python sees a stable thread.
/// 2. **Reentrancy interleaving.** Actor methods only guarantee one *body* runs at a time — but
///    when that body suspends at an `await`, the executor is free to pick up the next caller. So
///    even a serial actor can have two `yt_dlp` calls suspended on it simultaneously, tramping
///    each other's interpreter state. We fix this with **strict Task-chaining** through `pending`:
///    new callers don't just `await` to enter the actor, they explicitly wait for the previous
///    Task to fully finish before starting their own yt-dlp.
@available(iOS 17.0, *)
actor PythonRunner {
    static let shared = PythonRunner()

    /// `nonisolated` so we can log from anywhere — including the detached pump task
    /// without an actor hop. Used by every choke point on the Link-probe / YouTube-download
    /// path so a TestFlight log can pinpoint exactly which step stalled.
    @ObservationIgnored private nonisolated let log = AppLog(subsystem: "com.leshko.freetube", category: "PythonRunner")

    /// Priority levels for incoming yt-dlp work. `.high` is reserved for downloads the user is
    /// actively waiting on (e.g. tapping a video in search results — they want playback now).
    /// `.low` is the default for background work (playlist Download All, queue prefetch).
    /// Within the same priority, items are processed FIFO. A high-priority arrival jumps ahead
    /// of every pending low-priority item but **cannot** preempt the currently-running yt-dlp:
    /// Python's interpreter has no safe interrupt point.
    enum Priority {
        case high
        case low
    }

    /// Pins this actor to a dedicated background-thread executor (NOT the main actor's executor and
    /// NOT the cooperative pool). GCD's serial queue gives us thread stability "in practice" —
    /// back-to-back jobs on the same serial queue use the same worker thread, which is what
    /// PythonKit needs.
    private nonisolated let executor = PythonSerialExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    /// A unit of work runnable on the Python-isolated execution context. Each job handles
    /// its own completion (resuming whatever continuation the public-API call created), so
    /// `pump()` just runs them sequentially without having to know what kind they are.
    /// This unification lets us serialize yt-dlp downloads AND one-off Python operations
    /// (e.g. `YtDlpUpdater`'s version read) through the same FIFO — without it, two paths
    /// calling `Python.attemptImport` from different cooperative-pool workers would race
    /// CPython's interpreter state and crash with `_PyTuple_FromArray` / `init_fs_encoding`.
    private typealias Job = @Sendable () async -> Void

    private var highPriority: [Job] = []
    private var lowPriority: [Job] = []
    /// True while a yt-dlp invocation is in flight. The pump loop sets this on entry and clears
    /// on exit; any reentrant `run(…)` calls that arrive during the `await` see this flag, just
    /// enqueue their ticket, and exit without spawning a parallel pump.
    private var isRunning = false

    private init() {}

    /// Submit a yt-dlp run. The call suspends until this ticket reaches the front of its
    /// priority lane AND any in-flight yt-dlp finishes — guaranteeing strict serialization
    /// (Python interpreter can only host one yt-dlp at a time) while letting `.high` callers
    /// jump ahead of any pending `.low` backlog.
    ///
    /// Default priority is `.low`. Pass `.high` from playback paths where the user is actively
    /// waiting for the video to start (search/home tap, play-next, mini-player resume).
    func run(argv: [String],
             progress: @escaping @Sendable ([String: PythonObject]) -> Void,
             log ytLog: @escaping @Sendable (String, String) -> Void,
             priority: Priority = .low) async throws {
        log.info("[PythonRunner.run] enqueue priority=\(String(describing: priority), privacy: .private) argv0=\(argv.first ?? "?", privacy: .private)")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let log = self.log
            let job: Job = {
                log.info("[PythonRunner.run] job starting freetube_yt_dlp")
                do {
                    try await freetube_yt_dlp(argv: argv, progress: progress, log: ytLog)
                    log.info("[PythonRunner.run] job completed")
                    continuation.resume()
                } catch {
                    log.error("[PythonRunner.run] job threw: \(String(describing: error), privacy: .private)")
                    continuation.resume(throwing: error)
                }
            }
            switch priority {
            case .high: highPriority.append(job)
            case .low:  lowPriority.append(job)
            }
            log.info("[PythonRunner.run] enqueued; spawning pump (queue high=\(self.highPriority.count, privacy: .private) low=\(self.lowPriority.count, privacy: .private) isRunning=\(self.isRunning, privacy: .private))")
            // Spawn a pump task — if one's already running it's a no-op, otherwise it drains
            // the queues sequentially. Detached to keep the priority on the work, not on the
            // caller (a UI-tap-priority caller shouldn't pin the entire download chain to that
            // priority — see `.utility` choice in the pump loop).
            Task { await self.pump() }
        }
    }

    /// Run an arbitrary Python-touching closure serialized through this runner's FIFO.
    /// Use for one-off operations that need a Python interpreter (e.g. `YtDlpUpdater`'s
    /// post-download version read via `Python.attemptImport("yt_dlp")`) so they never
    /// race in-flight yt-dlp work on a different cooperative-pool worker.
    ///
    /// **Always jumps to `.high` priority** — these are short, user-facing operations
    /// (a stuck version read holds up Settings UI feedback). The yt-dlp lane has its own
    /// `.high` for play-now taps, so `runIsolated` work and a play-now tap still interleave
    /// fairly, just both ahead of any background backlog.
    ///
    /// Same execution context as `run(argv:)`: a `Task.detached(priority: .utility)`
    /// inside `pump()`. Don't put SwiftUI / main-actor work in here — only Python.
    func runIsolated<T: Sendable>(_ work: @Sendable @escaping () async throws -> T) async throws -> T {
        log.info("[PythonRunner.runIsolated] enqueue (queue high=\(self.highPriority.count, privacy: .private) low=\(self.lowPriority.count, privacy: .private) isRunning=\(self.isRunning, privacy: .private))")
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let log = self.log
            let job: Job = {
                log.info("[PythonRunner.runIsolated] job starting work closure")
                do {
                    let result = try await work()
                    log.info("[PythonRunner.runIsolated] work returned successfully")
                    continuation.resume(returning: result)
                } catch {
                    log.error("[PythonRunner.runIsolated] work threw: \(String(describing: error), privacy: .private)")
                    continuation.resume(throwing: error)
                }
            }
            highPriority.append(job)
            log.info("[PythonRunner.runIsolated] enqueued; spawning pump")
            Task { await self.pump() }
        }
    }

    /// Drains the queues one ticket at a time. Always pulls from `highPriority` first, so a
    /// `.high` arrival during a long `.low` backlog runs immediately after the currently-executing
    /// item — not at the end of the queue.
    ///
    /// **Why `freetube_yt_dlp(...)` instead of the package's `yt_dlp(...)`:** the package's
    /// function doesn't expose a splice point between `injectFakePopen` (which replaces
    /// `subprocess.Popen` with an ffmpeg-only `Pop`) and `ydl.download`. We need to insert
    /// `PythonJSBridge.install()` at exactly that point so yt-dlp's `deno`-based n-cipher
    /// solver transparently routes through our JavaScriptCore shim. See
    /// `Core/JavaScript/FreeTubeYtDlp.swift` for the longer rationale.
    ///
    /// **Why `Task.detached(priority: .utility) { ... }` and NOT plain `Task { ... }`:** this
    /// project has `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` set. Under that setting, an
    /// unstructured `Task { ... }` closure (with no explicit isolation) is treated as
    /// `@MainActor` — even when created from inside a non-main actor like `PythonRunner`. The
    /// inner `try await freetube_yt_dlp(...)` would then execute on the main thread, dragging
    /// every Python eval, SSL handshake, and yt-dlp extractor call onto main and producing
    /// a long "main thread hung" stack (visible as `_ssl__SSLSocket_do_handshake` → … →
    /// `freetube_yt_dlp` → `closure #1 in PythonRunner.pump()` on Thread 1).
    ///
    /// `Task.detached` is the explicit "do NOT inherit isolation" form — it always runs in a
    /// nonisolated context (cooperative thread pool). That's also the historical behavior the
    /// PythonRunner architecture was designed for: CPython runs on a stable cooperative-pool
    /// worker, off the main thread, off the PythonSerialExecutor queue (so GCD priority
    /// escalation from main awaiting `.utility` doesn't apply either).
    ///
    /// **Don't change this back to plain `Task { ... }` without also turning off
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION` for this file.** Plain `Task` only worked before that
    /// build setting was introduced.
    /// `@_optimize(none)` is intentionally kept here even though the project-level
    /// `SWIFT_OPTIMIZATION_LEVEL = "-Onone"` for Release already disables optimization.
    /// It belongs to the diagnostic-clutter set noted in commit 137ead99 ("All 19 critical
    /// PythonKit dlsym symbols present") that should only be reverted **one at a time,**
    /// after each TestFlight build confirms the previous step still works. Reverting all
    /// three (this annotation + the two pbxproj knobs) at once is what caused the
    /// TestFlight hang where yt-dlp update + Link probe spin forever — Swift's whole-module
    /// optimizer breaks the PythonKit/CPython single-thread interpreter discipline.
    @_optimize(none)
    private func pump() async {
        guard !isRunning else {
            log.info("[PythonRunner.pump] already running, exiting")
            return
        }
        isRunning = true
        defer {
            isRunning = false
            log.info("[PythonRunner.pump] queue drained, exiting")
        }
        log.info("[PythonRunner.pump] entering drain loop (high=\(self.highPriority.count, privacy: .private) low=\(self.lowPriority.count, privacy: .private))")

        var ticketNumber = 0
        while let job = takeNext() {
            ticketNumber += 1
            let n = ticketNumber
            log.info("[PythonRunner.pump] ticket #\(n, privacy: .private) starting on detached .utility task")
            // Each job already owns its continuation and handles its own throwing; we just
            // run it on the cooperative pool and wait for completion before pulling the
            // next item. Strict serialization — never two Python interpreters at once.
            let task = Task.detached(priority: .utility) {
                await job()
            }
            _ = await task.value
            log.info("[PythonRunner.pump] ticket #\(n, privacy: .private) finished; next…")
        }
    }

    private func takeNext() -> Job? {
        if !highPriority.isEmpty { return highPriority.removeFirst() }
        if !lowPriority.isEmpty { return lowPriority.removeFirst() }
        return nil
    }
}

/// Serializes every call into the ffmpeg C library.
///
/// **Why this is necessary:** `FFmpegSupport.ffmpeg(_:)` is a re-entrant entry point into a C
/// library with shared global state — most painfully the `+faststart` post-pass (which calls
/// `ff_format_shift_data` to move the moov atom to the front of the file). That pass walks
/// global I/O buffers and is *not* thread-safe; two concurrent invocations on the cooperative
/// thread pool race on `_platform_memmove` and crash with EXC_BAD_ACCESS. The `Hook.m` shim also
/// uses `setjmp`/`longjmp`, which has undefined behavior across concurrent calls.
///
/// Parallel playlist downloads (Download All firing N `ensureDownloaded` tasks at once) was the
/// trigger that exposed this — each yt-dlp completion fed into its own `Task.detached` ffmpeg
/// call. With this actor, every ffmpeg invocation chains strictly behind the previous one
/// through `pending`, same FIFO pattern `PythonRunner` uses for yt-dlp.
@available(iOS 17.0, *)
actor FFmpegRunner {
    static let shared = FFmpegRunner()

    /// Tail of the in-flight FIFO. New callers await this before invoking ffmpeg, so only one
    /// ffmpeg call is ever in flight at a time even though the actor body itself can suspend.
    private var pending: Task<Void, Never>?

    private init() {}

    /// Runs ffmpeg with the given argv off the main actor and returns its exit code. Concurrent
    /// callers are queued — they don't run until the previous ffmpeg call has fully returned.
    func run(_ args: [String]) async -> Int32 {
        let previous = pending

        // Detach onto a `.utility` worker so the ffmpeg C work doesn't block the actor's own
        // executor *and* doesn't compete with main-thread UI priority. We `await previous?.value`
        // first to enforce the serial-FIFO invariant.
        let task = Task<Int32, Never>.detached(priority: .utility) {
            await previous?.value
            return Int32(ffmpeg(args))
        }

        pending = Task<Void, Never> { _ = await task.value }

        return await task.value
    }
}

/// `SerialExecutor` that dispatches all jobs to a single serial `DispatchQueue`. The queue's
/// worker-thread stability is what makes Python happy — Python's per-thread state was set up
/// on whichever worker handled the first job and stays valid because GCD reuses the same worker
/// for the queue's subsequent jobs.
@available(iOS 17.0, *)
final class PythonSerialExecutor: SerialExecutor, @unchecked Sendable {
    // `.utility` keeps the Python thread off `.userInitiated` priority — downloads are
    // background work, not UI-blocking, so they shouldn't compete with the main thread for
    // CPU. With `.userInitiated`, list scrolling visibly stuttered while yt-dlp was reading
    // SSL data.
    private let queue = DispatchQueue(label: "com.leshko.freetube.python", qos: .utility)

    func enqueue(_ job: UnownedJob) {
        let unowned = asUnownedSerialExecutor()
        queue.async {
            job.runSynchronously(on: unowned)
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

/// Owns the on-disk video cache, runs YoutubeDL-iOS to fetch new ones, and surfaces progress so UI
/// can render a live transfer queue.
///
/// Playback and downloads use yt-dlp's default extraction policy. If the service does not
/// provide a permitted media file, the operation fails; no alternate player profile or token
/// check workaround is attempted.
///
/// **Progress:** the manager publishes a single `AsyncStream<[DownloadTaskSnapshot]>` that any
/// observer can subscribe to. Both the Downloads screen and the per-tab badge read from it.
@available(iOS 17.0, *)
@Observable
@MainActor
final class DownloadManager: TemporaryDownloading {
    static let shared = DownloadManager()

    /// Live snapshots of every in-flight + recently completed download. Both the Downloads screen
    /// and the tab-badge model observe this directly via `@Observable`. Previous design used a
    /// single-consumer `AsyncStream` which silently dropped events for the second subscriber — that
    /// is why the Downloads tab looked empty while the badge was incrementing.
    private(set) var activeTasks: [DownloadTaskSnapshot] = []

    /// Per-video downloaded progress (0…1). The player observes this so the mini-player and the
    /// full-screen player can render a progress overlay while a file is being fetched.
    private(set) var progressByVideoID: [String: Double] = [:]
    /// Per-video human-readable phase label ("video", "audio", "muxing"). yt-dlp downloads multiple
    /// streams sequentially under the same id, so we surface which one is currently in-flight to
    /// avoid the confusing "Downloading 100%" → "Downloading 0%" → "Downloading 100%" sequence.
    private(set) var phaseByVideoID: [String: String] = [:]

    private var tasks: [String: DownloadTaskSnapshot] = [:]

    /// Throttles the progress publish stream. yt-dlp emits progress events 5–10× per second per
    /// active download, and each `publish(snapshot:)` writes to 3 `@Observable` dictionaries plus
    /// rebuilds `activeTasks`. With several parallel downloads (Download All) the main actor was
    /// processing 30+ Observable mutations per second, and SwiftUI's per-mutation diff pass was
    /// what users felt as "scrolling stutters while downloading". We coalesce: if a video's most
    /// recent publish was less than `progressPublishMinInterval` ago, the new event is dropped.
    /// The next event arriving after the window catches up automatically, and terminal events
    /// (`finished` / `error`) bypass throttling entirely so we never miss a completion.
    private var lastProgressPublishedAt: [String: ContinuousClock.Instant] = [:]
    private let progressPublishMinInterval: Duration = .milliseconds(200)

    /// Coalesces concurrent `ensureDownloaded` calls for the same video so we don't start two
    /// downloads in parallel for the same id (which would race on the destination path).
    private var inflight: [String: Task<URL, Error>] = [:]
    private let preferences = UserPreferences()
    @ObservationIgnored private let log = AppLog(subsystem: "com.leshko.freetube", category: "DownloadManager")
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    private var currentPath: NWPath?

    private init() {
        startMonitoringPath()
    }

    // MARK: - Public surface

    /// Returns the local file URL for a downloaded video, or nil if it isn't on disk.
    /// Pure filesystem check — no I/O beyond `fileExists`. Called from SwiftUI bodies, so
    /// no logging here.
    func localFile(for videoID: String) -> URL? {
        let url = Self.fileURL(for: videoID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Either returns the existing local file URL, or downloads the video via yt-dlp and returns
    /// the freshly-written path. Coalesces parallel callers for the same `videoID`.
    ///
    /// `priority` controls where the download lands in `PythonRunner`'s queue. `.userInitiated`
    /// — the call comes from a play tap, the user is actively waiting — jumps ahead of any
    /// pending `.background` items (playlist Download All, queue prefetch). The currently-running
    /// yt-dlp cannot be preempted, but the new high-priority item runs immediately after it.
    func ensureDownloaded(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        log.info("ensureDownloaded(\(video.id, privacy: .private)) — title=\"\(video.title, privacy: .private)\" quality=\(quality.rawValue, privacy: .private) priority=\(String(describing: priority), privacy: .private)")
        if let existing = localFile(for: video.id) {
            log.info("ensureDownloaded(\(video.id, privacy: .private)): cache hit, skipping yt-dlp")
            return existing
        }

        if let inflightTask = inflight[video.id] {
            log.info("ensureDownloaded(\(video.id, privacy: .private)): joining inflight task")
            return try await inflightTask.value
        }

        log.info("ensureDownloaded(\(video.id, privacy: .private)): checking network gate (allowCellular=\(self.preferences.allowCellularDownloads, privacy: .private))")
        try await waitForAllowedNetwork()
        log.info("ensureDownloaded(\(video.id, privacy: .private)): network gate passed, spawning download task")

        let task = Task<URL, Error> { @MainActor [weak self] in
            guard let self else { throw YouTubeServiceError.unknown(NSError(domain: "DownloadManager", code: -1)) }
            defer { self.inflight[video.id] = nil }
            return try await self.runYoutubeDLDownload(video: video, quality: quality, priority: priority)
        }
        inflight[video.id] = task
        return try await task.value
    }

    /// Removes the downloaded file (if any) plus its SwiftData row. Safe to call when nothing is on
    /// disk — just no-ops. The `context` parameter is kept for source compatibility but the actual
    /// SwiftData delete now goes through the background `PersistenceWriter` so we don't block the
    /// main thread on the SQL queue.
    func deleteDownloaded(videoID: String, context: ModelContext) {
        let url = Self.fileURL(for: videoID)
        // File-system backed: removing the file drops its xattr too. `DownloadsStore` posts
        // the change notification on our behalf so the Downloads tab refreshes.
        DownloadsStore.shared.delete(at: url)
        log.info("Deleted download \(videoID, privacy: .private)")
    }

    func cancel(taskID: String) {
        guard let snapshot = tasks[taskID] else { return }
        tasks[taskID] = nil
        publishSnapshots()
        if let task = inflight[snapshot.videoID] {
            task.cancel()
            inflight[snapshot.videoID] = nil
        }
    }

    // MARK: - TemporaryDownloading

    /// Legacy path retained to satisfy the resolver protocol. The new resolver calls
    /// `ensureDownloaded(video:quality:)` directly; this is just a thin wrapper.
    func downloadTemporary(videoID: String, format: VideoFormat) async throws -> URL {
        let placeholder = Video(
            id: videoID,
            title: videoID,
            channelID: "",
            channelName: "",
            channelThumbnailURL: nil,
            thumbnailURL: nil,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
        return try await ensureDownloaded(video: placeholder, quality: preferences.preferredQuality)
    }

    // MARK: - yt-dlp execution

    private func runYoutubeDLDownload(video: Video, quality: VideoQuality, priority: DownloadPriority = .background) async throws -> URL {
        let startedAt = Date()
        log.info("yt-dlp[\(video.id, privacy: .private)] runYoutubeDLDownload start quality=\(quality.rawValue, privacy: .private)")
        let snapshotID = UUID().uuidString
        log.debug("yt-dlp[\(video.id, privacy: .private)] snapshotID=\(snapshotID, privacy: .private) → state=queued")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID,
            videoID: video.id,
            title: video.title,
            state: .queued,
            createdAt: .now
        ))

        let destination = Self.fileURL(for: video.id)
        let downloadsDir = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        log.debug("yt-dlp[\(video.id, privacy: .private)] destination=\(destination.path, privacy: .private)")

        // Pre-download filesystem work — creating the dir and scanning for stale siblings — runs
        // on a `.utility` background task instead of blocking the main actor. With several
        // parallel downloads this saves measurable scroll-hitch time on every Download All tap.
        await Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
            } catch {
                // Best-effort — directory probably already exists from a prior download.
            }
            if let siblings = try? FileManager.default.contentsOfDirectory(at: downloadsDir, includingPropertiesForKeys: nil) {
                for url in siblings where url.lastPathComponent.hasPrefix("\(stem).") {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }.value

        // Use `,` (download multiple formats as separate files) instead of `+` (download + merge
        // via ffmpeg). yt-dlp's ffmpeg merger reliably hangs on iOS — once `Popen.communicate`
        // dispatches the merger ffmpeg subprocess we never see Python return. Doing the mux ourselves
        // via AVAssetExportSession is the robust path. We still keep a single-file fallback
        // (`best[ext=mp4]/best`) for the rare case where YouTube serves a combined progressive file.
        let formatString = Self.formatString(for: quality)
        log.debug("yt-dlp[\(video.id, privacy: .private)] format selector=\(formatString, privacy: .private)")
        // Output template includes `%(format_id)s` so individual streams land at predictable paths
        // we can find afterwards. Final destination is set by us after the Swift-side mux.
        let outputTemplate = destination.deletingPathExtension().path + ".%(format_id)s.%(ext)s"

        // yt-dlp argv. We force mp4 output, point `-o` at our canonical Downloads/<id>.mp4 path,
        // skip writing playlist info, and feed the cleanest possible argument set. The package's
        // global yt_dlp(argv:) routes through Python and intercepts subprocess.Popen for ffmpeg/ffprobe,
        // so the in-tree FFmpegSupport library handles muxing transparently.
        //
        // Never disable TLS certificate verification. If the embedded Python runtime has no
        // configured CA roots, the request must fail closed until a trusted CA bundle is added.
        //
        // Do not provide captured account cookies or override yt-dlp's standard player-client
        // and token requirements. Anonymous extraction is the only active mode.
        let argv: [String] = [
            "https://www.youtube.com/watch?v=\(video.id)",
            "-f", formatString,
            "-o", outputTemplate,
            "--no-playlist",
            "--no-progress",
            // **Concurrent fragment downloads.** For HLS/DASH streams yt-dlp downloads each
            // chunk sequentially by default — bumping this lets it fetch N fragments at once
            // over the same HTTP/2 connection. Doesn't change the total bytes pulled but cuts
            // wall-clock time, and is the closest thing to "parallel downloads" we can do
            // (Python/CPython requires single-thread interpreter access, so we can't run two
            // yt-dlp invocations side-by-side).
            //
            // Value is user-controlled via `UserPreferences.concurrentFragments`. We clamp here
            // as a defence-in-depth — `@AppStorage` can technically be poked to any Int.
            "--concurrent-fragments", "\(max(1, min(16, preferences.concurrentFragments)))",
            // Belt-and-braces: point yt-dlp at a nonexistent ffmpeg so even if some edge case tries
            // to add the merger postprocessor, it fails-fast at probe time and yt-dlp skips it
            // instead of hanging in `Popen.communicate`. Our Swift-side AVAssetExportSession mux is
            // the canonical join step now.
            "--ffmpeg-location", "/dev/null/no-ffmpeg"
        ]

        log.info("yt-dlp[\(video.id, privacy: .private)] argv=\(argv.joined(separator: " "), privacy: .private)")
        log.debug("yt-dlp[\(video.id, privacy: .private)] → state=downloading(0)")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID,
            videoID: video.id,
            title: video.title,
            state: .downloading(progress: 0),
            createdAt: .now
        ))

        do {
            log.info("yt-dlp[\(video.id, privacy: .private)] invoking yt_dlp() — first launch triggers Python module download (serialized on dedicated thread via PythonRunner)")
            try await PythonRunner.shared.run(argv: argv, progress: { [weak self] dict in
                guard let self else { return }
                // CRITICAL: PythonKit's `PythonObject` is reference-counted on Python's GIL thread.
                // If we capture the `[String: PythonObject]` dict into a `Task { @MainActor in ... }`
                // closure, the objects get released on a *different* thread when the task ends, and
                // PyReference.deinit crashes inside `_PyInterpreterState_GET`. So we must extract
                // every value we care about into Swift-native primitives RIGHT HERE on the calling
                // thread, then ship only those primitives across the actor boundary.
                let status = String(dict["status"] ?? "") ?? ""
                let downloaded = Int(dict["downloaded_bytes"] ?? 0) ?? 0
                let total = Int(dict["total_bytes"] ?? dict["total_bytes_estimate"] ?? 0) ?? 0
                let speed = Int(dict["speed"] ?? 0) ?? 0
                let eta = Int(dict["eta"] ?? 0) ?? 0
                // `filename` tells us which stream this hook is for: <id>.<itag>.mp4 vs <id>.<itag>.m4a.
                let filename = String(dict["filename"] ?? "") ?? ""
                let phase: String
                let lower = filename.lowercased()
                if lower.hasSuffix(".m4a") || lower.hasSuffix(".webm") && lower.contains("audio") {
                    phase = "audio"
                } else if lower.hasSuffix(".mp4") || lower.hasSuffix(".webm") {
                    phase = "video"
                } else {
                    phase = "stream"
                }
                Task { @MainActor [snapshotID, videoID = video.id, videoTitle = video.title] in
                    self.handleProgress(
                        status: status,
                        downloaded: downloaded,
                        total: total,
                        speed: speed,
                        eta: eta,
                        phase: phase,
                        snapshotID: snapshotID,
                        videoID: videoID,
                        videoTitle: videoTitle
                    )
                }
            }, log: { [weak self, log] level, message in
                // Keep yt-dlp's raw messages out of OSLog: they can include signed stream URLs.
                if level == "error" {
                    log.error("yt-dlp reported an error")
                } else if level == "warning" {
                    log.notice("yt-dlp reported a warning")
                } else {
                    log.debug("yt-dlp emitted a diagnostic")
                }
                // The "[Merger]" line is yt-dlp's last visible step before it hands off to ffmpeg.
                // ffmpeg runs CPU-bound on the device for 10–60s and emits no progress, so we flip
                // the progress overlay to a spinner ("Processing…") instead of leaving it at 100%.
                if message.contains("[Merger]") || message.contains("[ExtractAudio]") || message.contains("Fixup") {
                    let id = video.id
                    Task { @MainActor in
                        self?.progressByVideoID.removeValue(forKey: id)
                    }
                }
            }, priority: priority == .userInitiated ? .high : .low)
        } catch {
            log.error("yt-dlp download failed")
            publish(snapshot: DownloadTaskSnapshot(
                id: snapshotID,
                videoID: video.id,
                title: video.title,
                state: .failed("This content could not be downloaded."),
                createdAt: .now
            ))
            throw YouTubeServiceError.streamExtractionFailed
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        log.info("yt-dlp[\(video.id, privacy: .private)] returned after \(String(format: "%.1f", elapsed), privacy: .private)s — locating output files")

        // yt-dlp wrote individual streams to <id>.<format_id>.<ext> (e.g. wh4YepmEtZk.135.mp4 +
        // wh4YepmEtZk.140.m4a). Run the candidate scan off-main since `contentsOfDirectory` on a
        // Downloads folder with hundreds of files becomes a noticeable hitch.
        let intermediates: [URL] = await Task.detached(priority: .utility) {
            let candidates = (try? FileManager.default.contentsOfDirectory(at: downloadsDir, includingPropertiesForKeys: nil))?
                .filter { $0.lastPathComponent.hasPrefix("\(stem).") } ?? []
            // Don't include the canonical destination itself in mux inputs.
            return candidates.filter { $0.path != destination.path }
        }.value
        log.debug("yt-dlp[\(video.id, privacy: .private)] candidate files: \(intermediates.map(\.lastPathComponent).joined(separator: ", "), privacy: .private)")

        let videoFile = intermediates.first { url in
            ["mp4", "webm", "mkv"].contains(url.pathExtension.lowercased()) &&
            !url.lastPathComponent.contains(".\(stem).m4a") &&
            url.pathExtension.lowercased() != "m4a"
        }
        let audioFile = intermediates.first { ["m4a", "mp3", "aac", "opus"].contains($0.pathExtension.lowercased()) }

        if let videoFile, let audioFile {
            log.info("yt-dlp[\(video.id, privacy: .private)] muxing video=\(videoFile.lastPathComponent, privacy: .private) audio=\(audioFile.lastPathComponent, privacy: .private)")
            do {
                try await muxToDestination(video: videoFile, audio: audioFile, destination: destination)
            } catch {
                log.error("yt-dlp[\(video.id, privacy: .private)] Swift-side mux failed: \(String(describing: error), privacy: .private)")
                publish(snapshot: DownloadTaskSnapshot(
                    id: snapshotID,
                    videoID: video.id,
                    title: video.title,
                    state: .failed("Could not combine video + audio"),
                    createdAt: .now
                ))
                throw YouTubeServiceError.streamExtractionFailed
            }
            // Clean up the per-stream intermediates off-main — `removeItem` for each one is sync,
            // and with N parallel downloads finishing back-to-back this can add up.
            let toRemove = intermediates
            await Task.detached(priority: .utility) {
                for url in toRemove {
                    try? FileManager.default.removeItem(at: url)
                }
            }.value
        } else if let single = intermediates.first {
            // Single combined progressive file — just rename it to the destination.
            log.info("yt-dlp[\(video.id, privacy: .private)] single-file mode (no mux needed): \(single.lastPathComponent, privacy: .private)")
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: single, to: destination)
            } catch {
                log.error("yt-dlp[\(video.id, privacy: .private)] could not move \(single.path, privacy: .private) → destination: \(String(describing: error), privacy: .private)")
                throw YouTubeServiceError.streamExtractionFailed
            }
        }

        if !FileManager.default.fileExists(atPath: destination.path) {
            log.error("yt-dlp completed without creating a media file")
            publish(snapshot: DownloadTaskSnapshot(
                id: snapshotID,
                videoID: video.id,
                title: video.title,
                state: .failed("This content could not be downloaded."),
                createdAt: .now
            ))
            throw YouTubeServiceError.streamExtractionFailed
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        log.info("yt-dlp[\(video.id, privacy: .private)] file on disk: size=\(fileSize, privacy: .private) bytes path=\(destination.path, privacy: .private)")

        log.debug("yt-dlp[\(video.id, privacy: .private)] writing download metadata xattr")
        await persistDownloaded(video: video, fileURL: destination)

        log.debug("yt-dlp[\(video.id, privacy: .private)] → state=completed")
        publish(snapshot: DownloadTaskSnapshot(
            id: snapshotID,
            videoID: video.id,
            title: video.title,
            state: .completed(destination),
            createdAt: .now
        ))
        // Drop the completed entry from `tasks` after a moment so the in-progress section clears.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.tasks[snapshotID] = nil
            self.publishSnapshots()
        }

        log.info("yt-dlp[\(video.id, privacy: .private)] SUCCESS in \(String(format: "%.1f", elapsed), privacy: .private)s → \(destination.path, privacy: .private)")
        return destination
    }

    /// Renders a yt-dlp progress event into a snapshot and a log line. Takes Swift primitives —
    /// PythonObject extraction happens upstream on Python's GIL thread, see the progress closure in
    /// `runYoutubeDLDownload`.
    private func handleProgress(
        status: String,
        downloaded: Int,
        total: Int,
        speed: Int,
        eta: Int,
        phase: String,
        snapshotID: String,
        videoID: String,
        videoTitle: String
    ) {
        let progress = total > 0 ? max(0, min(1, Double(downloaded) / Double(total))) : 0

        if status == "downloading" {
            // Throttle: skip if this video's last publish was within the min-interval window. The
            // next callback that arrives outside the window will pick up the latest progress
            // value, so the UI stays accurate, just less twitchy.
            let now = ContinuousClock.now
            if let last = lastProgressPublishedAt[videoID], (now - last) < progressPublishMinInterval {
                return
            }
            lastProgressPublishedAt[videoID] = now

            log.debug("yt-dlp[\(videoID, privacy: .private)] \(phase, privacy: .private) progress: \(String(format: "%.1f", progress * 100), privacy: .private)% (\(downloaded, privacy: .private)/\(total, privacy: .private) B) speed=\(speed, privacy: .private) B/s eta=\(eta, privacy: .private)s")
            // Avoid an Observable write when the phase didn't actually change. SwiftUI's
            // `@Observable` macro fires on every assignment, even to the same value.
            if phaseByVideoID[videoID] != phase {
                phaseByVideoID[videoID] = phase
            }
            publish(snapshot: DownloadTaskSnapshot(
                id: snapshotID,
                videoID: videoID,
                title: videoTitle,
                state: .downloading(progress: progress),
                createdAt: .now
            ))
        } else if status == "finished" {
            log.info("yt-dlp[\(videoID, privacy: .private)] \(phase, privacy: .private) finished — moving to next phase")
            // Clear known progress so the UI overlay flips from "Downloading 100%" to a spinner.
            progressByVideoID.removeValue(forKey: videoID)
            // Reset throttle so the next phase (audio after video, or mux) gets its first event
            // through immediately rather than waiting out the window from the previous phase.
            lastProgressPublishedAt.removeValue(forKey: videoID)
            // Note: don't clear phase here — keep showing the last label until the next downloading
            // event sets it.
        } else if status == "error" {
            log.error("yt-dlp[\(videoID, privacy: .private)] progress hook reports error")
            lastProgressPublishedAt.removeValue(forKey: videoID)
        } else {
            log.debug("yt-dlp[\(videoID, privacy: .private)] progress hook status=\(status, privacy: .private)")
        }
    }

    // MARK: - SwiftData

    private func persistDownloaded(video: Video, fileURL: URL) async {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let thumb = await downloadThumbnailData(url: video.thumbnailURL)
        log.debug("persistDownloaded(\(video.id, privacy: .private)) thumb=\(thumb == nil ? "nil" : "\(thumb!.count)B", privacy: .private) size=\(size, privacy: .private)")
        // File-system + xattr backed (no SwiftData): the metadata travels with the file.
        // `DownloadsStore.write` compresses the thumbnail to ~10 KB JPEG and posts the
        // change notification so the Downloads tab re-renders.
        DownloadsStore.shared.write(
            videoID: video.id,
            title: video.title,
            channelName: video.channelName,
            formatID: "ytdl",
            originalURL: nil,
            rawThumbnail: thumb,
            at: fileURL
        )
        log.info("persistDownloaded(\(video.id, privacy: .private)) wrote xattr size=\(size, privacy: .private) bytes")
        enforceCacheLimit()
    }

    /// Runs the LRU eviction sweep against the user's current cache-size preference. The newest
    /// download is preserved (the one we just persisted), so this never sabotages the playback
    /// request that triggered it. Now driven by `DownloadsStore` over the filesystem.
    private func enforceCacheLimit() {
        let limit = UserPreferences().downloadCacheLimit.bytes
        DownloadsStore.shared.enforceCacheLimit(limit)
    }

    private func downloadThumbnailData(url: URL?) async -> Data? {
        guard let url else { return nil }
        return try? await URLSession.shared.data(from: url).0
    }

    // MARK: - Muxing (direct ffmpeg call, no Python)

    /// Combines a video-only mp4 with an audio-only m4a into a single mp4 using `ffmpeg -c copy`.
    ///
    /// **Why ffmpeg:** yt-dlp delivers YouTube's DASH-fragmented mp4. AVFoundation parses these
    /// containers with halved frame rate (per-frame PTS values in the fragmented mp4 read as 2× the
    /// real values), so any AVAssetExportSession/AVAssetReader-based mux produces a doubled-duration
    /// output. `ffmpeg -c copy` is the canonical fixup — it rewrites the moov atom into a regular
    /// (non-fragmented) mp4 with correct timestamps without re-encoding.
    ///
    /// **Why not via yt-dlp's Popen:** the previous hang we hit was Python's `Popen.communicate`
    /// never returning after ffmpeg's `longjmp` tore through the Python interpreter's stack. Calling
    /// `FFmpegSupport.ffmpeg(_:)` *directly* from Swift sidesteps Python entirely — the longjmp
    /// lands at the C `setjmp` inside the library and control returns to Swift cleanly.
    private func muxToDestination(video: URL, audio: URL, destination: URL) async throws {
        log.info("mux via ffmpeg: video=\(video.lastPathComponent, privacy: .private) audio=\(audio.lastPathComponent, privacy: .private)")
        try? FileManager.default.removeItem(at: destination)

        let args: [String] = [
            "ffmpeg",
            "-y",
            "-hide_banner",
            "-loglevel", "warning",
            "-i", video.path,
            "-i", audio.path,
            "-c", "copy",
            "-map", "0:v:0",
            "-map", "1:a:0",
            "-movflags", "+faststart",
            destination.path
        ]
        log.info("ffmpeg argv: \(args.joined(separator: " "), privacy: .private)")

        let startedAt = Date()
        // Route every ffmpeg invocation through the shared `FFmpegRunner` actor. ffmpeg's C
        // library is **not** thread-safe — the `+faststart` post-pass crashes on concurrent
        // calls (see FFmpegRunner doc comment). Plain `Task.detached` here was the bug: each
        // parallel playlist download finishing its yt-dlp step fired its own ffmpeg detach,
        // and two of them stomping global buffers blew up inside `ff_format_shift_data`.
        let exitCode = await FFmpegRunner.shared.run(args)
        let elapsed = Date().timeIntervalSince(startedAt)
        log.info("ffmpeg returned exit=\(exitCode, privacy: .private) in \(String(format: "%.1f", elapsed), privacy: .private)s")

        guard exitCode == 0 else {
            log.error("ffmpeg failed exit=\(exitCode, privacy: .private)")
            throw YouTubeServiceError.streamExtractionFailed
        }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            log.error("ffmpeg returned 0 but output missing at \(destination.path, privacy: .private)")
            throw YouTubeServiceError.streamExtractionFailed
        }

        // Sanity-log the final duration so any future regression is obvious in os_log.
        let asset = AVURLAsset(url: destination)
        if let dur = try? await asset.load(.duration) {
            log.info("ffmpeg-muxed file duration=\(dur.seconds, privacy: .private)s path=\(destination.lastPathComponent, privacy: .private)")
        }
    }

    /// Legacy AVAssetExportSession path — kept private and unused for now. It can't handle YouTube's
    /// DASH-fragmented mp4 correctly (see `muxToDestination` for the gory details).
    @available(*, deprecated)
    private func muxViaAVFoundation(video: URL, audio: URL, destination: URL) async throws {
        log.info("mux: video=\(video.lastPathComponent, privacy: .private) audio=\(audio.lastPathComponent, privacy: .private)")
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)

        async let videoTracksTask = videoAsset.loadTracks(withMediaType: .video)
        async let audioTracksTask = audioAsset.loadTracks(withMediaType: .audio)
        async let videoDurationTask = videoAsset.load(.duration)
        async let audioDurationTask = audioAsset.load(.duration)

        let (vTracks, aTracks, videoDur, audioDur) = try await (
            videoTracksTask, audioTracksTask, videoDurationTask, audioDurationTask
        )

        guard let videoTrack = vTracks.first else {
            log.error("mux: no video track in \(video.lastPathComponent, privacy: .private)")
            throw YouTubeServiceError.streamExtractionFailed
        }
        guard let audioTrack = aTracks.first else {
            log.error("mux: no audio track in \(audio.lastPathComponent, privacy: .private)")
            throw YouTubeServiceError.streamExtractionFailed
        }

        let videoTrackRange = try await videoTrack.load(.timeRange)
        let audioTrackRange = try await audioTrack.load(.timeRange)
        let videoSegments = try await videoTrack.load(.segments)
        let audioSegments = try await audioTrack.load(.segments)

        log.info("mux: asset durations video=\(videoDur.seconds, privacy: .private)s audio=\(audioDur.seconds, privacy: .private)s")
        log.info("mux: track ranges video=[start=\(videoTrackRange.start.seconds, privacy: .private), dur=\(videoTrackRange.duration.seconds, privacy: .private)] audio=[start=\(audioTrackRange.start.seconds, privacy: .private), dur=\(audioTrackRange.duration.seconds, privacy: .private)]")
        log.info("mux: segments video=\(videoSegments.count, privacy: .private) audio=\(audioSegments.count, privacy: .private)")
        for (i, seg) in videoSegments.enumerated() {
            log.info("mux:   video.seg[\(i, privacy: .private)] empty=\(seg.isEmpty, privacy: .private) src=[\(seg.timeMapping.source.start.seconds, privacy: .private), dur=\(seg.timeMapping.source.duration.seconds, privacy: .private)] tgt=[\(seg.timeMapping.target.start.seconds, privacy: .private), dur=\(seg.timeMapping.target.duration.seconds, privacy: .private)]")
        }
        for (i, seg) in audioSegments.enumerated() {
            log.info("mux:   audio.seg[\(i, privacy: .private)] empty=\(seg.isEmpty, privacy: .private) src=[\(seg.timeMapping.source.start.seconds, privacy: .private), dur=\(seg.timeMapping.source.duration.seconds, privacy: .private)] tgt=[\(seg.timeMapping.target.start.seconds, privacy: .private), dur=\(seg.timeMapping.target.duration.seconds, privacy: .private)]")
        }

        // The track's *real* media content range is the first non-empty segment's source range.
        // Edit lists can stack multiple identical segments to produce a presentation that plays the
        // same bytes twice; we ignore that and only insert the underlying media data once.
        let firstVideoSegment = videoSegments.first(where: { !$0.isEmpty }).map { $0.timeMapping.source }
        let firstAudioSegment = audioSegments.first(where: { !$0.isEmpty }).map { $0.timeMapping.source }
        let videoMediaRange = firstVideoSegment ?? CMTimeRange(start: .zero, duration: videoDur)
        let audioMediaRange = firstAudioSegment ?? CMTimeRange(start: .zero, duration: audioDur)
        log.info("mux: chosen video media range=[start=\(videoMediaRange.start.seconds, privacy: .private), dur=\(videoMediaRange.duration.seconds, privacy: .private)]")
        log.info("mux: chosen audio media range=[start=\(audioMediaRange.start.seconds, privacy: .private), dur=\(audioMediaRange.duration.seconds, privacy: .private)]")

        let cap = CMTimeMinimum(videoDur, audioDur)
        let mergedDuration = CMTimeMinimum(
            CMTimeMinimum(videoMediaRange.duration, audioMediaRange.duration),
            cap
        )
        log.info("mux: merged target duration=\(mergedDuration.seconds, privacy: .private)s (cap=\(cap.seconds, privacy: .private)s)")

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            log.error("mux: failed to create composition tracks")
            throw YouTubeServiceError.streamExtractionFailed
        }

        // Read from each segment's media-domain start (which AVFoundation uses to look up samples in
        // the underlying mdat) and clamp to the merged duration so neither track plays past where
        // both have content. Both inserts target composition timeline `.zero` — overlay, not concat.
        let videoInsertRange = CMTimeRange(start: videoMediaRange.start, duration: mergedDuration)
        let audioInsertRange = CMTimeRange(start: audioMediaRange.start, duration: mergedDuration)
        log.info("mux: inserting video range=[\(videoInsertRange.start.seconds, privacy: .private), dur=\(videoInsertRange.duration.seconds, privacy: .private)] audio range=[\(audioInsertRange.start.seconds, privacy: .private), dur=\(audioInsertRange.duration.seconds, privacy: .private)]")
        try compVideo.insertTimeRange(videoInsertRange, of: videoTrack, at: .zero)
        try compAudio.insertTimeRange(audioInsertRange, of: audioTrack, at: .zero)

        log.info("mux: composition built. duration=\(composition.duration.seconds, privacy: .private)s tracks=\(composition.tracks.count, privacy: .private)")
        for (i, track) in composition.tracks.enumerated() {
            log.info("mux:  comp.tracks[\(i, privacy: .private)] mediaType=\(track.mediaType.rawValue, privacy: .private) segments=\(track.segments.count, privacy: .private) timeRange=[start=\(track.timeRange.start.seconds, privacy: .private), dur=\(track.timeRange.duration.seconds, privacy: .private)]")
        }

        // Diagnostic — if the composition is somehow longer than the media-duration cap, the rest of
        // the file would be garbage on playback. Bail rather than ship a broken mp4.
        if composition.duration > CMTimeMultiplyByFloat64(cap, multiplier: 1.05) {
            log.error("mux: composition duration \(composition.duration.seconds, privacy: .private)s exceeds 105%% of media cap \(cap.seconds, privacy: .private)s — refusing to export this would be doubled")
            throw YouTubeServiceError.streamExtractionFailed
        }

        try? FileManager.default.removeItem(at: destination)

        // Passthrough first; only re-encode if passthrough refuses the codec combo.
        if try await runExport(composition: composition, preset: AVAssetExportPresetPassthrough, destination: destination) {
            await logExportedDuration(destination)
            log.info("mux: passthrough export succeeded → \(destination.path, privacy: .private)")
            return
        }
        log.notice("mux: passthrough rejected the codec combo, re-encoding via HighestQuality preset")
        if try await runExport(composition: composition, preset: AVAssetExportPresetHighestQuality, destination: destination) {
            await logExportedDuration(destination)
            log.info("mux: re-encode succeeded → \(destination.path, privacy: .private)")
            return
        }
        throw YouTubeServiceError.streamExtractionFailed
    }

    /// Loads the duration of the exported file and logs it. Helps confirm the mux produced a file
    /// of the expected length — if you ever see "doubled" again, this line catches it.
    private func logExportedDuration(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            log.info("mux: exported file duration=\(duration.seconds, privacy: .private)s path=\(url.lastPathComponent, privacy: .private)")
        }
    }

    /// Runs one `AVAssetExportSession` invocation against `composition` with `preset` and writes to
    /// `destination`. Returns true on .completed, false on .cancelled, throws on .failed.
    private func runExport(composition: AVMutableComposition, preset: String, destination: URL) async throws -> Bool {
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            log.error("mux: could not init AVAssetExportSession for preset=\(preset, privacy: .private)")
            return false
        }
        session.outputURL = destination
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        log.debug("mux: export start preset=\(preset, privacy: .private)")
        await session.export()

        switch session.status {
        case .completed:
            return true
        case .failed:
            let err = session.error?.localizedDescription ?? "unknown"
            log.error("mux: export failed preset=\(preset, privacy: .private) error=\(err, privacy: .private)")
            return false
        case .cancelled:
            log.notice("mux: export cancelled preset=\(preset, privacy: .private)")
            return false
        default:
            log.error("mux: export ended in unexpected state \(session.status.rawValue, privacy: .private)")
            return false
        }
    }

    // MARK: - File locations + format selection

    /// Canonical on-disk location for a downloaded video. Files land at the **Documents
    /// root** so they're visible in the system Files app under "On My iPhone" /
    /// "On My iPad" (gated by `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`
    /// in Info.plist). Every video gets a fixed `mp4` extension because yt-dlp's merger
    /// produces an mp4 container.
    static func fileURL(for videoID: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("\(videoID).mp4")
    }

    /// Builds a yt-dlp `-f` format string honoring the user's quality preference.
    ///
    /// **yt-dlp evaluates `/` left-to-right and picks the FIRST clause that matches.** So clause
    /// order matters a lot: we want it to prefer a single combined progressive file when one is
    /// available (skips the Swift-side ffmpeg mux entirely), and only fall back to the split
    /// `bestvideo,bestaudio` path when no combined file fits the cap.
    ///
    /// At 360p YouTube ships itag 18 (h264 + aac combined mp4) for nearly every video — so a 360p
    /// preference should always end up as a single-file download. Above 360p YouTube only delivers
    /// DASH-split streams, so the split clause kicks in and our ffmpeg mux joins them.
    ///
    /// We use `,` (download as separate files) instead of `+` (yt-dlp's merger) because yt-dlp's
    /// ffmpeg invocation hangs on iOS — see `muxToDestination` for the Swift-side replacement.
    private static func formatString(for quality: VideoQuality) -> String {
        if quality == .audioOnly {
            return "bestaudio[ext=m4a]/bestaudio"
        }
        if let cap = quality.heightCap, cap > 0 {
            return [
                // 1. Single combined progressive mp4 within the height cap (itag 18 for 360p).
                "best[height<=\(cap)][ext=mp4]",
                // 2. Same but any container (covers rare webm progressive).
                "best[height<=\(cap)]",
                // 3. Fall back to split DASH streams — our Swift-side mux joins them.
                "bestvideo[height<=\(cap)][ext=mp4],bestaudio[ext=m4a]",
                // 4. Whatever yt-dlp considers best as a last resort.
                "best"
            ].joined(separator: "/")
        }
        return "best[ext=mp4]/best/bestvideo[ext=mp4],bestaudio[ext=m4a]"
    }

    // MARK: - Networking gate + snapshots

    private func startMonitoringPath() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            Task { @MainActor in self.currentPath = path }
        }
        pathMonitor.start(queue: DispatchQueue(label: "DownloadManager.path"))
    }

    private func waitForAllowedNetwork() async throws {
        // Permissive default: if the user allows cellular, never block.
        if preferences.allowCellularDownloads { return }
        let path = currentPath ?? pathMonitor.currentPath
        if path.usesInterfaceType(.wifi) { return }
        throw YouTubeServiceError.network(NSError(
            domain: "FreeTube.DownloadManager",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Cellular downloads are disabled in Settings, but Wi-Fi isn't currently available."]
        ))
    }

    private func publish(snapshot: DownloadTaskSnapshot) {
        tasks[snapshot.id] = snapshot
        if case .downloading(let value) = snapshot.state {
            progressByVideoID[snapshot.videoID] = value
        } else if case .completed = snapshot.state {
            progressByVideoID.removeValue(forKey: snapshot.videoID)
        } else if case .failed = snapshot.state {
            progressByVideoID.removeValue(forKey: snapshot.videoID)
        }
        publishSnapshots()
    }

    /// Publish a snapshot owned by a different downloader (currently just `URLDownloadManager`)
    /// into the shared transfer-queue. The convention is that **external snapshots use an
    /// `id` prefixed with `"fetch-"`** so cancel-routing in `DownloadsViewModel.cancel` knows
    /// to delegate back to the originating manager. Removal is handled by the publisher —
    /// when an external download finishes, it calls `removeExternalSnapshot(id:)` after the
    /// usual 2-second auto-dismiss delay (matching the YouTube flow's UX).
    func publishExternal(snapshot: DownloadTaskSnapshot) {
        publish(snapshot: snapshot)
    }

    /// Remove a previously-published external snapshot. Called by the originating downloader
    /// once it's decided the row should disappear from the transfer queue. No-op if the id
    /// is unknown (terminal snapshots may have already been swept).
    func removeExternalSnapshot(id: String) {
        tasks[id] = nil
        publishSnapshots()
    }

    private func publishSnapshots() {
        activeTasks = Array(tasks.values).sorted { $0.createdAt > $1.createdAt }
        log.debug("publishSnapshots: \(self.activeTasks.count, privacy: .private) entries")
    }
}
