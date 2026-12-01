import SwiftUI
import Kingfisher

@available(iOS 17.0, *)
struct VideoDetailScreen: View {
    @State private var model: VideoDetailViewModel
    @Environment(PlayerStateManager.self) private var player
    @State private var showingAccountUnavailable = false
    @State private var preferences = UserPreferences()

    init(videoID: String) {
        _model = State(wrappedValue: VideoDetailViewModel(videoID: videoID))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                thumbnail

                if let info = model.info {
                    metaBlock(info)
                    actionsRow(info)
                    descriptionBlock(info)
                    recommendedBlock(info)
                } else if model.isLoading {
                    LoadingView()
                } else {
                    EmptyStateView(systemImage: "play.rectangle",
                                   title: "Couldn't load video",
                                   message: "Pull to retry.")
                }
            }
            .padding(.vertical)
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        .errorToast(Bindable(model).errorState)
        .alert("Sign-in unavailable", isPresented: $showingAccountUnavailable) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Likes and online playlists need an official sign-in flow, which is not available in this build.")
        }
    }

    private var thumbnail: some View {
        Button {
            if let video = model.info?.video { player.load(video) }
        } label: {
            ZStack {
                KFImage(model.info?.video.thumbnailURL)
                    .thumbnail(size: CGSize(width: 400, height: 225)) {
                        Color.gray.opacity(0.2)
                    }
                    .resizable()
                    .scaledToFill()
                    .aspectRatio(16/9, contentMode: .fit)
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 4)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func metaBlock(_ info: VideoInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(info.video.title).font(.headline)
            if let views = info.video.viewCount {
                Text("\(views) views").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func actionsRow(_ info: VideoInfo) -> some View {
        HStack(spacing: 20) {
            Button {
                showingAccountUnavailable = true
            } label: {
                Label("\(info.likeCount ?? 0)", systemImage: info.isLikedByUser ? "hand.thumbsup.fill" : "hand.thumbsup")
            }
            Button {
                showingAccountUnavailable = true
            } label: {
                Image(systemName: info.isDislikedByUser ? "hand.thumbsdown.fill" : "hand.thumbsdown")
            }
            if let shareURL = URL(string: "https://www.youtube.com/watch?v=\(info.video.id)") {
                ShareLink(item: shareURL) {
                Label("Share", systemImage: "square.and.arrow.up")
                }
            }
            Button {
                showingAccountUnavailable = true
            } label: {
                Label("Save", systemImage: "bookmark")
            }
            Button {
                Task {
                    do {
                        _ = try await DownloadManager.shared.ensureDownloaded(
                            video: info.video,
                            quality: preferences.preferredQuality,
                            priority: .userInitiated
                        )
                    } catch {
                        model.errorState = ErrorState(from: error)
                    }
                }
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal)
        .tint(.accentColor)
    }

    @ViewBuilder
    private func descriptionBlock(_ info: VideoInfo) -> some View {
        if let text = info.descriptionText, !text.isEmpty {
            Text(text).font(.footnote).padding(.horizontal)
        }
    }

    @ViewBuilder
    private func recommendedBlock(_ info: VideoInfo) -> some View {
        if !info.recommended.isEmpty {
            SectionHeader(title: "Up next")
            ForEach(info.recommended) { video in
                VideoRow(video: video) {
                    player.load(video)
                }
            }
        }
    }
}
