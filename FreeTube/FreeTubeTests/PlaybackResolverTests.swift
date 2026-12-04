import XCTest
@testable import FreeTube

@MainActor
final class PlaybackResolverTests: XCTestCase {
    func testResolveReturnsCachedFileWithoutStartingDownload() async throws {
        let cachedURL = URL(fileURLWithPath: "/tmp/cached-video.mp4")
        let downloads = MockDownloads(cachedURL: cachedURL)
        let resolver = PlaybackResolver(downloads: downloads)

        let result = try await resolver.resolve(videoID: "video-123", quality: .p720)

        XCTAssertEqual(result, .localFile(cachedURL))
        XCTAssertEqual(downloads.downloadCount, 0)
    }

    func testResolveDownloadsCacheMissAndReturnsLocalFile() async throws {
        let downloadedURL = URL(fileURLWithPath: "/tmp/downloaded-video.mp4")
        let downloads = MockDownloads(downloadedURL: downloadedURL)
        let resolver = PlaybackResolver(downloads: downloads)

        let result = try await resolver.resolve(videoID: "video-456", quality: .p1080)

        XCTAssertEqual(result, .localFile(downloadedURL))
        XCTAssertEqual(downloads.downloadCount, 1)
        XCTAssertEqual(downloads.lastVideo?.id, "video-456")
        XCTAssertEqual(downloads.lastQuality, .p1080)
        XCTAssertEqual(downloads.lastPriority, .userInitiated)
    }

    func testResolvePropagatesDownloadFailure() async {
        let downloads = MockDownloads(error: MockError.unavailable)
        let resolver = PlaybackResolver(downloads: downloads)

        do {
            _ = try await resolver.resolve(videoID: "video-789", quality: .auto)
            XCTFail("Expected the download error to be propagated")
        } catch {
            XCTAssertEqual(error as? MockError, .unavailable)
        }
    }
}

@MainActor
private final class MockDownloads: DownloadManagerLike {
    let cachedURL: URL?
    let downloadedURL: URL
    let error: MockError?
    private(set) var downloadCount = 0
    private(set) var lastVideo: Video?
    private(set) var lastQuality: VideoQuality?
    private(set) var lastPriority: DownloadPriority?

    init(
        cachedURL: URL? = nil,
        downloadedURL: URL = URL(fileURLWithPath: "/tmp/video.mp4"),
        error: MockError? = nil
    ) {
        self.cachedURL = cachedURL
        self.downloadedURL = downloadedURL
        self.error = error
    }

    func localFile(for videoID: String) -> URL? {
        cachedURL
    }

    func ensureDownloaded(
        video: Video,
        quality: VideoQuality,
        priority: DownloadPriority
    ) async throws -> URL {
        downloadCount += 1
        lastVideo = video
        lastQuality = quality
        lastPriority = priority
        if let error { throw error }
        return downloadedURL
    }
}

private enum MockError: Error, Equatable {
    case unavailable
}
