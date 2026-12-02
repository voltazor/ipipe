import SwiftUI
import YTCore

/// What is shown under the player: title, like and download buttons, description and comments.
struct VideoDetailView: View {
    @Environment(AppModel.self) private var model
    @State private var video: Video
    @State private var rating: Rating?
    @State private var expanded = false
    @State private var errorText: String?
    private let collapse: () -> Void

    init(video: Video, collapse: @escaping () -> Void) {
        _video = State(initialValue: video)
        self.collapse = collapse
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                actions
                downloadStatus
                saveStatus
                if let errorText { ErrorBanner(text: errorText) }
                description
                Divider()
                CommentsSection(videoID: video.id, commentCount: video.commentCount)
            }
            .padding()
        }
        .task { await load() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(video.title).font(.headline)
                Spacer()
                Button(action: collapse) { Image(systemName: "chevron.down.circle.fill").font(.system(size: 33)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Collapse")
            }
            HStack(spacing: 0) {
                if !video.channelTitle.isEmpty {
                    Button(video.channelTitle) {
                        model.showChannel(Channel(id: video.channelID, title: video.channelTitle))
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .disabled(video.channelID.isEmpty) // Opened from a link or the server, details not loaded yet.
                    .lineLimit(1)
                    Text(" · ")
                }
                Text(headerLine).lineLimit(1)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private var headerLine: String {
        var parts: [String] = []
        if let views = video.viewCount { parts.append("\(Format.count(views)) views") }
        parts.append(Format.ago(video.publishedAt))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var actions: some View {
        HStack(spacing: 12) {
            ratingButton(.like, label: video.likeCount.map(Format.count) ?? "Like", icon: "hand.thumbsup")
            ratingButton(.dislike, label: "Dislike", icon: "hand.thumbsdown").labelStyle(.iconOnly)
            Spacer()
            downloadButton
        }
    }

    private func ratingButton(_ value: Rating, label: String, icon: String) -> some View {
        Button {
            Task { await rate(rating == value ? .none : value) }
        } label: {
            Label(label, systemImage: rating == value ? "\(icon).fill" : icon)
        }
        .buttonStyle(.bordered)
        .disabled(rating == nil)
    }

    @ViewBuilder private var downloadButton: some View {
        switch model.downloads.active[video.id] {
        case .onServer, .transferring:
            Button { model.removeDownload(video.id) } label: { Label("Cancel", systemImage: "xmark.circle") }
                .buttonStyle(.bordered)
        case .failed, nil:
            if model.downloads.localFile(for: video.id) != nil {
                Menu {
                    Button("Remove download", systemImage: "trash", role: .destructive) { model.removeDownload(video.id) }
                } label: {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                }
                .buttonStyle(.bordered)
            } else {
                Button { model.downloads.download(video, from: model.server) } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .disabled(video.liveState != .none)
            }
        }
    }

    /// Progress of saving the video to the phone.
    @ViewBuilder private var saveStatus: some View {
        switch model.downloads.active[video.id] {
        case .onServer(let fraction):
            progressLine(fraction, "Saving to phone: waiting for the server (\(Int(fraction * 100))%)")
        case .transferring(let fraction):
            progressLine(fraction, "Saving to phone: \(Int(fraction * 100))%")
        case .failed(let message):
            ErrorBanner(text: "Download failed. \(message)")
        case nil:
            EmptyView()
        }
    }

    private func progressLine(_ fraction: Double, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: fraction)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// How much of the video the home server has, while it is still downloading.
    @ViewBuilder private var downloadStatus: some View {
        if let job = model.player.job, model.player.video?.id == video.id, job.state == .downloading || job.state == .queued {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: job.progress)
                Text("On server: \(Int(job.progress * 100))% · \(Format.bytes(job.sizeBytes))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var description: some View {
        if !video.description.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(video.description).font(.footnote).lineLimit(expanded ? nil : 3).textSelection(.enabled)
                Button(expanded ? "Show less" : "Show more") { expanded.toggle() }.font(.footnote.weight(.semibold))
            }
        }
    }

    private func load() async {
        do {
            if let fresh = try await model.library.video(id: video.id) {
                video = fresh
                try? model.library.store.updateHistoryDetails(fresh) // It may have been opened with less known about it.
            }
            rating = try await model.library.rating(videoID: video.id)
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func rate(_ newRating: Rating) async {
        let previous = rating
        rating = newRating // Optimistic; rolled back if the API call fails.
        do {
            try await model.library.rate(videoID: video.id, rating: newRating)
            errorText = nil
        } catch {
            rating = previous
            errorText = model.message(for: error)
        }
    }
}
