import SwiftUI
import YTCore

/// Where a row on the Playlists tab leads.
private enum PlaylistRoute: Hashable {
    case history
    case playlist(Playlist)
}

/// The Playlists tab: this iPhone's watch history first, then liked videos, then the user's own playlists.
/// YouTube's Watch Later and watch history are not offered: the Data API no longer returns them.
struct PlaylistsView: View {
    @Environment(AppModel.self) private var model
    @State private var playlists: [Playlist] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var naming = false
    @State private var newTitle = ""

    var body: some View {
        List {
            if let errorText { ErrorBanner(text: errorText) }
            Section {
                NavigationLink(value: PlaylistRoute.history) {
                    PlaylistRow(title: "History", systemImage: "clock.arrow.circlepath", subtitle: "Played in this app")
                }
                NavigationLink(value: PlaylistRoute.playlist(.liked)) {
                    PlaylistRow(title: Playlist.liked.title, systemImage: "hand.thumbsup")
                }
            }
            Section("Your playlists") {
                ForEach(playlists) { playlist in
                    NavigationLink(value: PlaylistRoute.playlist(playlist)) {
                        PlaylistRow(playlist: playlist)
                    }
                }
                if playlists.isEmpty {
                    if loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("No playlists yet.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationDestination(for: PlaylistRoute.self) { route in
            switch route {
            case .history: HistoryView().navigationTitle("History").inlineTitle()
            case .playlist(let playlist): PlaylistView(playlist: playlist)
            }
        }
        .toolbar {
            Button("New playlist", systemImage: "plus") {
                newTitle = ""
                naming = true
            }
        }
        .newPlaylistAlert(isPresented: $naming, title: $newTitle) { title in
            Task { await create(title) }
        }
        .refreshable { await load(force: true) }
        .task { await load(force: false) }
    }

    private func load(force: Bool) async {
        loading = true
        defer { loading = false }
        do {
            playlists = try await model.library.playlists(forceRefresh: force)
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func create(_ title: String) async {
        do {
            _ = try await model.library.createPlaylist(title: title)
            await load(force: true)
        } catch {
            errorText = model.message(for: error)
        }
    }
}

struct PlaylistRow: View {
    var title: String
    var systemImage = "list.bullet"
    var thumbnailURL: URL?
    var subtitle: String?

    init(title: String, systemImage: String, subtitle: String? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
    }

    init(playlist: Playlist) {
        title = playlist.title
        thumbnailURL = playlist.thumbnailURL
        let count = playlist.itemCount.map { $0 == 1 ? "1 video" : "\($0) videos" }
        subtitle = [count, playlist.privacy?.capitalized].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if thumbnailURL != nil {
                    Thumbnail(url: thumbnailURL)
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.2))
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .overlay { Image(systemName: systemImage).font(.title3).foregroundStyle(.secondary) }
                }
            }
            .frame(width: 80)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The videos in one playlist, 50 at a time. Swiping a video away removes it from the playlist (for liked
/// videos: removes the like).
private struct PlaylistView: View {
    @Environment(AppModel.self) private var model
    let playlist: Playlist
    @State private var items: [PlaylistVideo] = []
    @State private var nextPageToken: String?
    @State private var loading = false
    @State private var loaded = false
    @State private var errorText: String?

    var body: some View {
        List {
            if let errorText { ErrorBanner(text: errorText) }
            ForEach(items) { item in
                Button {
                    model.open(item.video)
                } label: {
                    VideoRow(video: item.video, progress: model.watchProgress[item.video.id])
                }
                .buttonStyle(.plain)
                .videoActions(item.video)
            }
            .onDelete { offsets in
                let removed = offsets.map { items[$0] }
                items.remove(atOffsets: offsets)
                Task { await remove(removed) }
            }
            if nextPageToken != nil, !loading {
                Button("Load more") { Task { await load(more: true) } }
            }
            if loading, !items.isEmpty { ProgressView().frame(maxWidth: .infinity) }
        }
        .listStyle(.plain)
        .overlay {
            if items.isEmpty {
                if !loaded {
                    ProgressView()
                } else if errorText == nil {
                    ContentUnavailableView("No videos", systemImage: "list.bullet", description: Text("This playlist is empty."))
                }
            }
        }
        .navigationTitle(playlist.title)
        .inlineTitle()
        .refreshable { await load(force: true) }
        .task { if !loaded { await load() } }
    }

    private func load(more: Bool = false, force: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        do {
            let page = try await model.library.playlistVideos(
                playlistID: playlist.id, pageToken: more ? nextPageToken : nil, forceRefresh: force
            )
            items = more ? items + page.items.filter { new in !items.contains { $0.id == new.id } } : page.items
            nextPageToken = page.nextPageToken
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    /// Already gone from the list; reloads it if YouTube refuses, so the list shows what is really there.
    private func remove(_ removed: [PlaylistVideo]) async {
        do {
            for item in removed {
                try await model.library.remove(item, from: playlist)
            }
            errorText = nil
        } catch {
            errorText = model.message(for: error)
            await load(force: true)
        }
    }
}

/// Opened from a video's long-press menu: pick one of the user's playlists (or make one) to add the video to.
struct AddToPlaylistSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let video: Video
    @State private var playlists: [Playlist] = []
    @State private var loading = true
    @State private var adding: String?
    @State private var errorText: String?
    @State private var naming = false
    @State private var newTitle = ""

    var body: some View {
        NavigationStack {
            List {
                if let errorText { ErrorBanner(text: errorText) }
                Section {
                    Button {
                        newTitle = ""
                        naming = true
                    } label: {
                        Label("New playlist", systemImage: "plus")
                    }
                    ForEach(playlists.filter(\.acceptsVideos)) { playlist in
                        Button {
                            Task { await add(to: playlist) }
                        } label: {
                            HStack {
                                PlaylistRow(playlist: playlist)
                                Spacer()
                                if adding == playlist.id { ProgressView() }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if loading, playlists.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                } footer: {
                    Text("Adding a video costs 50 of the 10,000 daily API units. \(model.library.ledger.remaining.formatted()) left today.")
                }
            }
            .disabled(adding != nil)
            .navigationTitle("Add to playlist")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .newPlaylistAlert(isPresented: $naming, title: $newTitle) { title in
                Task { await createAndAdd(title) }
            }
            .task { await load() }
        }
        .presentationDetents([.medium, .large])
    }

    private func load() async {
        defer { loading = false }
        do {
            playlists = try await model.library.playlists()
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func add(to playlist: Playlist) async {
        adding = playlist.id
        defer { adding = nil }
        do {
            try await model.library.add(videoID: video.id, to: playlist)
            dismiss()
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func createAndAdd(_ title: String) async {
        adding = ""
        defer { adding = nil }
        do {
            let playlist = try await model.library.createPlaylist(title: title)
            playlists.insert(playlist, at: 0)
            adding = playlist.id
            try await model.library.add(videoID: video.id, to: playlist)
            dismiss()
        } catch {
            errorText = model.message(for: error)
        }
    }
}

private extension View {
    /// Asks for the name of a new private playlist; calls `create` with the trimmed name.
    func newPlaylistAlert(isPresented: Binding<Bool>, title: Binding<String>, create: @escaping (String) -> Void) -> some View {
        alert("New playlist", isPresented: isPresented) {
            TextField("Name", text: title)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = title.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { create(name) }
            }
        } message: {
            Text("The playlist is private. Creating it costs 50 API units.")
        }
    }
}
