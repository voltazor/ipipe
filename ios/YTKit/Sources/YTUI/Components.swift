import SwiftUI
import YTCore

enum Format {
    /// `3723` → `1:02:03`, `45` → `0:45`.
    static func duration(_ seconds: Int) -> String {
        let (hours, minutes, secs) = (seconds / 3600, seconds % 3600 / 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    static func count(_ value: Int) -> String {
        value.formatted(.number.notation(.compactName))
    }

    static func ago(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }

    static func bytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .file))
    }
}

struct Thumbnail: View {
    let url: URL?

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct Avatar: View {
    let url: URL?
    var size: CGFloat = 36

    var body: some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Color.gray.opacity(0.2)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct VideoRow: View {
    let video: Video
    var showChannel = true
    /// How far the video was watched (0...1); nil if it was never played.
    var progress: Double?
    /// When it was last played, for the history; shown in place of the plain "Watched" mark.
    var watchedAt: Date?

    /// Close enough to the end to count as watched.
    static let watchedThreshold = 0.95
    private var watched: Bool { (progress ?? 0) >= Self.watchedThreshold }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Thumbnail(url: video.thumbnailURL)
                .opacity(watched ? 0.6 : 1)
                .overlay(alignment: .bottomTrailing) { badge }
                .overlay(alignment: .bottom) { progressBar }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(width: 150)
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title).font(.subheadline.weight(.medium)).lineLimit(3)
                    .foregroundStyle(watched ? .secondary : .primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if watched || watchedAt != nil {
                    HStack(spacing: 4) {
                        if watched { Image(systemName: "checkmark.circle.fill") }
                        Text(watchedAt.map { "Watched \(Format.ago($0))" } ?? "Watched")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// A red line along the bottom of the thumbnail for the part already watched.
    @ViewBuilder private var progressBar: some View {
        if let progress, progress > 0 {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Color.white.opacity(0.4)
                    Color.red.frame(width: geometry.size.width * progress)
                }
            }
            .frame(height: 3)
        }
    }

    @ViewBuilder private var badge: some View {
        let text: String? = switch video.liveState {
        case .live: "LIVE"
        case .upcoming: "UPCOMING"
        case .none: video.durationSeconds.map(Format.duration)
        }
        if let text {
            Text(text)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(video.liveState == .live ? Color.red : Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                .foregroundStyle(.white)
                .padding(4)
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if showChannel { parts.append(video.channelTitle) }
        if let views = video.viewCount { parts.append("\(Format.count(views)) views") }
        parts.append(Format.ago(video.publishedAt))
        return parts.joined(separator: " · ")
    }
}

/// A list of videos; tapping one opens the player.
struct VideoList: View {
    @Environment(AppModel.self) private var model
    let videos: [Video]
    var showChannel = true

    var body: some View {
        ForEach(videos) { video in
            Button {
                model.open(video)
            } label: {
                VideoRow(video: video, showChannel: showChannel, progress: model.watchProgress[video.id])
            }
            .buttonStyle(.plain)
            .videoActions(video)
        }
    }
}

/// What a long press on a video in a list offers: marking it watched, adding it to a playlist, having it
/// fetched by the media server, or saving it to the phone.
private struct VideoActions: ViewModifier {
    @Environment(AppModel.self) private var model
    let video: Video

    func body(content: Content) -> some View {
        content.contextMenu {
            let isVOD = video.liveState == .none
            if (model.watchProgress[video.id] ?? 0) >= VideoRow.watchedThreshold {
                Button("Mark as unwatched", systemImage: "eye.slash") { model.setWatched(video, false) }
            } else {
                Button("Mark as watched", systemImage: "checkmark.circle") { model.setWatched(video, true) }
            }
            Button("Add to playlist", systemImage: "text.badge.plus") { model.playlistTarget = video }
            if model.server != nil {
                Button("Download to server", systemImage: "icloud.and.arrow.down") { model.saveOnServer(video) }
                    .disabled(!isVOD)
            }
            switch model.downloads.active[video.id] {
            case .onServer, .transferring:
                Button("Cancel download to phone", systemImage: "xmark.circle") { model.removeDownload(video.id) }
            case .failed, nil:
                if model.downloads.localFile(for: video.id) != nil {
                    Button("Remove from phone", systemImage: "trash", role: .destructive) { model.removeDownload(video.id) }
                } else {
                    Button("Download to phone", systemImage: "arrow.down.circle") {
                        model.downloads.download(video, from: model.server)
                    }
                    .disabled(!isVOD)
                }
            }
        }
    }
}

extension View {
    func videoActions(_ video: Video) -> some View {
        modifier(VideoActions(video: video))
    }
}

struct ErrorBanner: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.red)
    }
}

extension View {
    /// For a screen that brings its own header.
    func hidingNavigationBar() -> some View {
        #if os(iOS)
        toolbar(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }

    /// Hides the status bar and the home indicator, for full-screen video.
    func hidingSystemChrome(_ hidden: Bool) -> some View {
        #if os(iOS)
        statusBarHidden(hidden).persistentSystemOverlays(hidden ? .hidden : .automatic)
        #else
        self
        #endif
    }

    func inlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// Keyboard setup for typing a URL or a token: no autocorrect, no capitals.
    func literalInput() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
        #else
        autocorrectionDisabled()
        #endif
    }
}
