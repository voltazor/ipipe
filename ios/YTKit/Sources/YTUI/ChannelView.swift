import SwiftUI
import YTCore

/// A channel's page: name, handle, counts, subscribe button and description on top, then all
/// its uploads, a page at a time. What the feed knows of the channel stands in until the first page is
/// there, or if it cannot be loaded.
struct ChannelView: View {
    @Environment(AppModel.self) private var model
    let channel: Channel
    @State private var info: ChannelInfo?
    @State private var uploads: [Video] = []
    @State private var nextPageToken: String?
    @State private var loading = false
    /// The "hide Shorts" setting `uploads` was loaded with; nil until it has been loaded.
    @State private var loadedHidingShorts: Bool?
    @State private var expanded = false
    @State private var errorText: String?
    /// Nil until known.
    @State private var subscribed: Bool?
    @State private var changingSubscription = false
    @State private var confirmingUnsubscribe = false
    @State private var subscriptionError: String?

    private var feedVideos: [Video] {
        model.library.feed(limit: 100, channelID: channel.id, includeShorts: !model.hideShorts)
    }

    var body: some View {
        let videos = uploads.isEmpty ? feedVideos : uploads
        List {
            header.listRowSeparator(.hidden)
            if let errorText { ErrorBanner(text: errorText) }
            VideoList(videos: videos, showChannel: false)
            if nextPageToken != nil, !loading {
                Button("Load more") { Task { await loadUploads(more: true) } }
            }
            if loading { ProgressView().frame(maxWidth: .infinity) }
            if loadedHidingShorts != nil, videos.isEmpty, nextPageToken == nil, !loading, errorText == nil {
                Text("No videos.").foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .navigationTitle(info?.title ?? channel.title)
        .inlineTitle()
        .refreshable { await loadUploads(force: true) }
        .task {
            await loadSubscription()
            await loadInfo()
            // Also when coming back to the page after changing the setting.
            if loadedHidingShorts != model.hideShorts { await loadUploads() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Avatar(url: info?.thumbnailURL ?? channel.thumbnailURL, size: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(info?.title ?? channel.title).font(.title3.weight(.semibold)).lineLimit(2)
                    if let handle = info?.handle {
                        Text(handle).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let counts {
                        Text(counts).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            subscribeButton
            if let subscriptionError { ErrorBanner(text: subscriptionError) }
            if let description = info?.description, !description.isEmpty {
                Text(description).font(.footnote).lineLimit(expanded ? nil : 3)
                    .onTapGesture { expanded.toggle() }
                Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var subscribeButton: some View {
        Group {
            if subscribed == true {
                Button("Unsubscribe") { confirmingUnsubscribe = true }
                    .buttonStyle(.bordered)
            } else {
                Button("Subscribe") { Task { await setSubscribed(true) } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .disabled(subscribed == nil || changingSubscription)
        .confirmationDialog(
            "Unsubscribe from \(info?.title ?? channel.title)?", isPresented: $confirmingUnsubscribe, titleVisibility: .visible
        ) {
            Button("Unsubscribe", role: .destructive) { Task { await setSubscribed(false) } }
        }
    }

    private var counts: String? {
        guard let info else { return nil }
        var parts: [String] = []
        if let subscribers = info.subscriberCount { parts.append("\(Format.count(subscribers)) subscribers") }
        if let videos = info.videoCount { parts.append(videos == 1 ? "1 video" : "\(Format.count(videos)) videos") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func loadSubscription() async {
        guard !changingSubscription else { return }
        do {
            let current = try await model.library.isSubscribed(channelID: channel.id)
            guard !changingSubscription else { return }
            subscribed = current
            subscriptionError = nil
        } catch is CancellationError {
        } catch {
            subscriptionError = model.message(for: error)
        }
    }

    private func setSubscribed(_ subscribe: Bool) async {
        guard !changingSubscription else { return }
        changingSubscription = true
        defer { changingSubscription = false }
        do {
            if subscribe {
                // The page may have been opened with only the ID and name; the list also shows the picture.
                try await model.library.subscribe(to: Channel(
                    id: channel.id, title: info?.title ?? channel.title, thumbnailURL: info?.thumbnailURL ?? channel.thumbnailURL
                ))
            } else {
                try await model.library.unsubscribe(channelID: channel.id)
            }
            subscribed = subscribe
            subscriptionError = nil
        } catch {
            subscriptionError = model.message(for: error)
        }
    }

    private func loadInfo() async {
        do {
            info = try await model.library.channelInfo(id: channel.id)
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func loadUploads(more: Bool = false, force: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let hideShorts = model.hideShorts
        do {
            let page = try await model.library.channelUploads(
                of: channel, pageToken: more ? nextPageToken : nil, includeShorts: !hideShorts, forceRefresh: force
            )
            uploads = more ? uploads + page.items.filter { new in !uploads.contains { $0.id == new.id } } : page.items
            nextPageToken = page.nextPageToken
            loadedHidingShorts = hideShorts
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }
}
