import SwiftUI
import YTCore

/// The main screen: the subscriptions feed, with the search field on top. Putting the cursor in the field
/// switches the screen to search (recent searches first, results after submitting) until it is cancelled.
struct FeedView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var searching = false
    @FocusState private var fieldFocused: Bool

    // Search results
    @State private var submitted = ""
    @State private var results: [Video] = []
    @State private var nextPageToken: String?
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        Group {
            if searching {
                searchList
            } else {
                FeedList()
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !searching { OpenLinkButton() }
        }
        .safeAreaInset(edge: .top, spacing: 0) { searchBar }
        .hidingNavigationBar()
        .onChange(of: fieldFocused) { _, focused in
            if focused { searching = true }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search YouTube", text: $query)
                    .focused($fieldFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await search(query) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear text")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color.gray.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            if searching {
                Button("Cancel") { cancelSearch() }
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
        .animation(.default, value: searching)
    }

    /// Recent searches while nothing has been searched for (or the field was emptied), results otherwise.
    private var searchList: some View {
        List {
            if let errorText { ErrorBanner(text: errorText) }
            if submitted.isEmpty || query.isEmpty {
                recentSearches
            } else {
                Section {
                    VideoList(videos: results)
                    if nextPageToken != nil, !loading {
                        Button("Load more (100 quota units)") { Task { await search(submitted, more: true) } }
                    }
                } footer: {
                    quotaNote
                }
            }
            if loading { ProgressView().frame(maxWidth: .infinity) }
        }
        .listStyle(.plain)
    }

    @ViewBuilder private var recentSearches: some View {
        if model.recentSearches.isEmpty {
            Section {} footer: { quotaNote }
        } else {
            Section {
                ForEach(model.recentSearches, id: \.self) { recent in
                    Button {
                        query = recent
                        Task { await search(recent) }
                    } label: {
                        Label(recent, systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    offsets.map { model.recentSearches[$0] }.forEach(model.forgetSearch)
                }
                Button("Clear recent searches", role: .destructive) { model.clearRecentSearches() }
            } header: {
                Text("Recent searches")
            } footer: {
                quotaNote
            }
        }
    }

    private var quotaNote: some View {
        Text("A new search costs 100 of the 10,000 daily API units. \(model.library.ledger.remaining.formatted()) left today. Repeating a search within 24 hours is free.")
    }

    private func cancelSearch() {
        fieldFocused = false
        searching = false
        query = ""
        submitted = ""
        results = []
        nextPageToken = nil
        errorText = nil
    }

    private func search(_ text: String, more: Bool = false) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !loading else { return }
        fieldFocused = false
        loading = true
        defer { loading = false }
        if !more {
            // Show the new search at once instead of the previous results under a new heading.
            submitted = text
            results = []
            nextPageToken = nil
        }
        do {
            let page = try await model.library.search(text, pageToken: more ? nextPageToken : nil)
            results = more ? results + page.items.filter { new in !results.contains { $0.id == new.id } } : page.items
            nextPageToken = page.nextPageToken
            errorText = nil
            model.rememberSearch(text)
        } catch {
            errorText = model.message(for: error)
        }
    }
}

/// The subscriptions feed.
private struct FeedList: View {
    @Environment(AppModel.self) private var model
    @State private var videos: [Video] = []
    @State private var errorText: String?
    @State private var refreshing = false

    var body: some View {
        List {
            if let errorText { ErrorBanner(text: errorText) }
            VideoList(videos: videos)
        }
        .listStyle(.plain)
        .overlay {
            if videos.isEmpty {
                if refreshing {
                    ProgressView("Loading subscriptions…")
                } else {
                    ContentUnavailableView("No videos yet", systemImage: "tray", description: Text("Pull down to refresh."))
                }
            }
        }
        .refreshable { await refresh(force: true) }
        .task { await refresh(force: false) }
        .onChange(of: model.hideShorts) { videos = feed() }
    }

    private func feed() -> [Video] {
        model.library.feed(includeShorts: !model.hideShorts)
    }

    private func refresh(force: Bool) async {
        videos = feed()
        refreshing = true
        defer { refreshing = false }
        do {
            _ = try await model.library.refreshFeed(force: force)
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
        videos = feed()
    }
}

struct SubscriptionsView: View {
    @Environment(AppModel.self) private var model
    @State private var channels: [Channel] = []
    @State private var errorText: String?

    var body: some View {
        List {
            if let errorText { ErrorBanner(text: errorText) }
            ForEach(channels) { channel in
                NavigationLink(value: channel) {
                    HStack(spacing: 12) {
                        Avatar(url: channel.thumbnailURL)
                        Text(channel.title)
                    }
                }
            }
        }
        .listStyle(.plain)
        .refreshable { await load(force: true) }
        .task { await load(force: false) }
    }

    private func load(force: Bool) async {
        do {
            channels = try await model.library.subscriptions(forceRefresh: force)
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }
}
