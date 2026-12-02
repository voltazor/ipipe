import Foundation

public struct FeedRefreshSummary: Equatable, Sendable {
    public var newVideos = 0
    /// Channels whose RSS feed failed and that were not covered by the API fallback either.
    public var failedChannels = 0
    /// True when the refresh was skipped because the last one was recent enough.
    public var skipped = false
}

/// What the UI talks to: YouTube data with caching in front, so screens can ask freely without
/// thinking about quota. Cache lifetimes are the constants in `TTL`.
public final class Library: Sendable {
    public enum TTL {
        public static let subscriptions: TimeInterval = 24 * 3600
        public static let feedRefresh: TimeInterval = 15 * 60
        public static let videoDetails: TimeInterval = 6 * 3600
        public static let liveVideoDetails: TimeInterval = 3600
        public static let rating: TimeInterval = 10 * 60
        public static let comments: TimeInterval = 10 * 60
        public static let search: TimeInterval = 24 * 3600
        public static let playlists: TimeInterval = 3600
        public static let channelInfo: TimeInterval = 24 * 3600
        public static let playlistItems: TimeInterval = 10 * 60
    }

    /// The feed only takes in uploads newer than this, and forgets videos older than twice this.
    static let feedWindow: TimeInterval = 30 * 86_400
    /// Upper bound on Data API fallback calls per refresh when RSS feeds fail (1 unit each).
    static let maxFallbackChannels = 25
    /// How many upload pages in a row may turn out to hold only Shorts before a channel page stops to ask.
    static let maxSkippedUploadPages = 5
    /// Search is refused when it would leave fewer units than this for everything else.
    public static let searchReserve = 500

    public let store: Store
    public let ledger: QuotaLedger
    private let client: YouTubeClient
    private let rss: RSSFetcher
    private let now: @Sendable () -> Date

    public init(store: Store, client: YouTubeClient, rss: RSSFetcher, ledger: QuotaLedger, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.client = client
        self.rss = rss
        self.ledger = ledger
        self.now = now
    }

    // MARK: Subscriptions and feed

    public func subscriptions(forceRefresh: Bool = false) async throws -> [Channel] {
        let cached = try store.channels()
        if !forceRefresh, !cached.isEmpty, try store.cached("subscriptions.fresh", as: Bool.self, now: now()) == true {
            return cached
        }
        do {
            let channels = try await client.subscriptions()
            try store.replaceChannels(channels)
            try store.cache(true, for: "subscriptions.fresh", ttl: TTL.subscriptions, now: now())
            return channels
        } catch where !cached.isEmpty && !forceRefresh {
            return cached // Offline or out of quota: an old list beats none.
        }
    }

    public func feed(limit: Int = 300, channelID: String? = nil, includeShorts: Bool = true) -> [Video] {
        (try? store.feed(limit: limit, channelID: channelID, includeShorts: includeShorts)) ?? []
    }

    /// Pulls every subscribed channel's RSS feed (no quota) and fetches metadata for videos not seen before
    /// (1 unit per 50). Skipped if the last refresh was under 15 minutes ago, unless forced.
    public func refreshFeed(force: Bool = false) async throws -> FeedRefreshSummary {
        var summary = FeedRefreshSummary()
        if !force, try store.cached("feed.fresh", as: Bool.self, now: now()) == true {
            summary.skipped = true
            return summary
        }
        let channels = try await subscriptions()
        let results = await rss.fetch(channelIDs: channels.map(\.id))
        let cutoff = now().addingTimeInterval(-Self.feedWindow)

        var candidateIDs: [String] = []
        var shortIDs: [String] = []
        var failed: [Channel] = []
        for channel in channels {
            switch results[channel.id] {
            case .entries(let entries):
                candidateIDs += entries.filter { $0.publishedAt >= cutoff }.map(\.videoID)
                shortIDs += entries.filter(\.isShort).map(\.videoID)
            case .notModified: break
            case .failed, nil: failed.append(channel)
            }
        }
        // The playlist API has no dates, so the age filter for these is applied after fetching metadata.
        // It cannot tell Shorts apart either; those are only recognised through RSS.
        for channel in failed.prefix(Self.maxFallbackChannels) {
            if let ids = try? await client.latestUploadIDs(of: channel) {
                candidateIDs += ids
            } else {
                summary.failedChannels += 1
            }
        }
        summary.failedChannels += max(0, failed.count - Self.maxFallbackChannels)

        let known = Set(try store.videos(ids: candidateIDs).map(\.id))
        var seen = Set<String>()
        let newIDs = candidateIDs.filter { !known.contains($0) && seen.insert($0).inserted }
        let stale = try store.staleLiveVideoIDs(before: now().addingTimeInterval(-TTL.liveVideoDetails), limit: 50)

        let fetched = try await client.videos(ids: newIDs + stale).filter { $0.publishedAt >= cutoff || stale.contains($0.id) }
        try store.upsert(fetched, inFeed: true, now: now())
        // Already stored, but perhaps only because it was opened or listed outside the feed.
        try store.addToFeed(Array(known), publishedAfter: cutoff)
        try store.markShorts(shortIDs) // Also flags videos stored before a later refresh identified them.
        try store.deleteVideos(publishedBefore: now().addingTimeInterval(-2 * Self.feedWindow))
        try store.cache(true, for: "feed.fresh", ttl: TTL.feedRefresh, now: now())
        summary.newVideos = fetched.filter { newIDs.contains($0.id) }.count
        return summary
    }

    // MARK: Channels

    /// Answered from the subscription list, so normally free, but up to a day behind changes made elsewhere.
    public func isSubscribed(channelID: String) async throws -> Bool {
        try await subscriptions().contains { $0.id == channelID }
    }

    /// 50 units. The stored list is edited rather than refetched: that is free, and YouTube's own list can
    /// lag behind a change. The next feed refresh brings in the channel's videos.
    public func subscribe(to channel: Channel) async throws {
        try await client.subscribe(channelID: channel.id)
        var channels = try store.channels().filter { $0.id != channel.id }
        let position = channels.firstIndex { $0.title.localizedCaseInsensitiveCompare(channel.title) == .orderedDescending }
        channels.insert(channel, at: position ?? channels.endIndex)
        try store.replaceChannels(channels)
        try store.resetFeed(channelID: channel.id)
        try store.removeCache(prefix: "feed.fresh")
    }

    /// 51 units: one to look up the subscription, 50 to delete it.
    public func unsubscribe(channelID: String) async throws {
        if let id = try await client.subscriptionID(channelID: channelID) {
            try await client.deleteSubscription(id: id)
        }
        try store.replaceChannels(try store.channels().filter { $0.id != channelID })
        try store.resetFeed(channelID: channelID)
    }

    /// Cached for a day. Nil if YouTube does not know the channel.
    public func channelInfo(id: String) async throws -> ChannelInfo? {
        if let cached: ChannelInfo = try store.cached("channel.\(id)", now: now()) { return cached }
        guard let info = try await client.channelInfo(id: id) else { return nil }
        try store.cache(info, for: "channel.\(id)", ttl: TTL.channelInfo, now: now())
        return info
    }

    /// One page of everything the channel has uploaded, newest first, at the cost of `playlistVideos`.
    /// Leaving out Shorts also reads the channel's list of Shorts (1 unit per 50 of them, as far back as
    /// the page reaches) and moves on to the next page if nothing else was on this one. After several
    /// such pages it can still return no videos and a `nextPageToken`.
    public func channelUploads(
        of channel: Channel, pageToken: String? = nil, includeShorts: Bool, forceRefresh: Bool = false
    ) async throws -> Page<Video> {
        guard let playlistID = channel.uploadsPlaylistID else { return Page(items: []) }
        var token = pageToken
        for attempt in 1... {
            let page = try await playlistVideos(playlistID: playlistID, pageToken: token, forceRefresh: forceRefresh)
            var videos = page.items.map(\.video)
            if !includeShorts, let oldest = videos.map(\.publishedAt).min() {
                let shorts = try await shortIDs(of: channel, backTo: oldest, forceRefresh: forceRefresh && attempt == 1)
                    .union(try store.shortIDs(among: videos.map(\.id))) // Known from RSS.
                videos.removeAll { shorts.contains($0.id) }
            }
            token = page.nextPageToken
            if !videos.isEmpty || token == nil || attempt == Self.maxSkippedUploadPages {
                return Page(items: videos, nextPageToken: token)
            }
        }
        return Page(items: [])
    }

    /// The channel's Shorts published since `date`, and possibly some older ones.
    private func shortIDs(of channel: Channel, backTo date: Date, forceRefresh: Bool) async throws -> Set<String> {
        guard let playlistID = channel.shortsPlaylistID else { return [] }
        var ids = Set<String>()
        var token: String?
        repeat {
            let page: Page<PlaylistEntry>
            do {
                page = try await cachedPage("playlist.\(playlistID).\(token ?? "")", ttl: TTL.playlistItems, forceRefresh: forceRefresh) {
                    do {
                        return try await self.client.playlistEntries(playlistID: playlistID, pageToken: token)
                    } catch YouTubeError.api(404, _, _) {
                        return Page(items: []) // The channel has no Shorts.
                    }
                }
            } catch YouTubeError.api {
                return ids // Undocumented list: better to show a few Shorts than no videos.
            }
            ids.formUnion(page.items.map(\.videoID))
            let oldest = page.items.compactMap(\.publishedAt).min() ?? .distantPast
            token = oldest < date ? nil : page.nextPageToken
        } while token != nil
        return ids
    }

    // MARK: Video details and rating

    public func video(id: String, forceRefresh: Bool = false) async throws -> Video? {
        let cached = try store.video(id: id)
        if let cached, !forceRefresh {
            let ttl = cached.video.liveState == .none ? TTL.videoDetails : TTL.liveVideoDetails
            if now().timeIntervalSince(cached.fetchedAt) < ttl { return cached.video }
        }
        do {
            guard let fresh = try await client.videos(ids: [id]).first else { return cached?.video }
            try store.upsert([fresh], inFeed: false, now: now())
            return fresh
        } catch where cached != nil {
            return cached?.video
        }
    }

    public func rating(videoID: String) async throws -> Rating {
        if let cached: Rating = try store.cached("rating.\(videoID)", now: now()) { return cached }
        let rating = try await client.rating(videoID: videoID)
        try store.cache(rating, for: "rating.\(videoID)", ttl: TTL.rating, now: now())
        return rating
    }

    public func rate(videoID: String, rating: Rating) async throws {
        try await client.rate(videoID: videoID, rating: rating)
        try store.cache(rating, for: "rating.\(videoID)", ttl: TTL.rating, now: now())
        try? store.removeCache(prefix: "playlist.\(Playlist.likedID).")
    }

    // MARK: Comments

    public func comments(videoID: String, pageToken: String? = nil, forceRefresh: Bool = false) async throws -> Page<Comment> {
        try await cachedPage("comments.\(videoID).\(pageToken ?? "")", ttl: TTL.comments, forceRefresh: forceRefresh) {
            try await self.client.commentThreads(videoID: videoID, pageToken: pageToken)
        }
    }

    public func replies(parentID: String, pageToken: String? = nil) async throws -> Page<Comment> {
        try await cachedPage("replies.\(parentID).\(pageToken ?? "")", ttl: TTL.comments, forceRefresh: false) {
            try await self.client.replies(parentID: parentID, pageToken: pageToken)
        }
    }

    public func postComment(videoID: String, text: String) async throws -> Comment {
        let comment = try await client.postComment(videoID: videoID, text: text)
        try? store.removeCache(prefix: "comments.\(videoID).")
        return comment
    }

    public func postReply(parentID: String, text: String) async throws -> Comment {
        let reply = try await client.postReply(parentID: parentID, text: text)
        try? store.removeCache(prefix: "replies.\(parentID).")
        return reply
    }

    // MARK: Playlists

    /// The user's own playlists. Refetched after an hour; an old list is returned when the API cannot be reached.
    public func playlists(forceRefresh: Bool = false) async throws -> [Playlist] {
        let cached: [Playlist]? = try store.cached("playlists.mine", now: now())
        if !forceRefresh, let cached, try store.cached("playlists.fresh", as: Bool.self, now: now()) == true {
            return cached
        }
        do {
            let playlists = try await client.myPlaylists()
            try store.cache(playlists, for: "playlists.mine", ttl: 365 * 86_400, now: now())
            try store.cache(true, for: "playlists.fresh", ttl: TTL.playlists, now: now())
            return playlists
        } catch where cached != nil && !forceRefresh {
            return cached ?? [] // Offline or out of quota: an old list beats none.
        }
    }

    /// One page of a playlist's videos (liked videos included). 1 unit per page, plus 1 for metadata of
    /// videos not cached yet; free for 10 minutes after. Deleted and private videos are left out.
    public func playlistVideos(playlistID: String, pageToken: String? = nil, forceRefresh: Bool = false) async throws -> Page<PlaylistVideo> {
        let entries: Page<PlaylistEntry> = try await cachedPage(
            "playlist.\(playlistID).\(pageToken ?? "")", ttl: TTL.playlistItems, forceRefresh: forceRefresh
        ) {
            if playlistID == Playlist.likedID {
                let page = try await self.client.likedVideos(pageToken: pageToken)
                try self.store.upsert(page.items, inFeed: false, now: self.now())
                return Page(items: page.items.map { PlaylistEntry(itemID: $0.id, videoID: $0.id) }, nextPageToken: page.nextPageToken)
            }
            return try await self.client.playlistEntries(playlistID: playlistID, pageToken: pageToken)
        }
        let ids = entries.items.map(\.videoID)
        let known = Set(try store.videos(ids: ids).map(\.id))
        let missing = Array(Set(ids.filter { !known.contains($0) }))
        if !missing.isEmpty {
            try store.upsert(try await client.videos(ids: missing), inFeed: false, now: now())
        }
        let videos = Dictionary(try store.videos(ids: ids).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Page(
            items: entries.items.compactMap { entry in videos[entry.videoID].map { PlaylistVideo(itemID: entry.itemID, video: $0) } },
            nextPageToken: entries.nextPageToken
        )
    }

    /// 50 units.
    public func add(videoID: String, to playlist: Playlist) async throws {
        try await client.addToPlaylist(playlistID: playlist.id, videoID: videoID)
        try? store.removeCache(prefix: "playlist.\(playlist.id).")
        try? store.removeCache(prefix: "playlists.fresh") // item counts changed
    }

    /// Takes an entry out of a playlist; for liked videos, removes the like. 50 units.
    public func remove(_ item: PlaylistVideo, from playlist: Playlist) async throws {
        if playlist.id == Playlist.likedID {
            try await rate(videoID: item.video.id, rating: .none)
            return
        }
        try await client.deletePlaylistItem(id: item.itemID)
        try? store.removeCache(prefix: "playlist.\(playlist.id).")
        try? store.removeCache(prefix: "playlists.fresh") // item counts changed
    }

    /// A new private playlist. 50 units.
    public func createPlaylist(title: String) async throws -> Playlist {
        let playlist = try await client.createPlaylist(title: title)
        try? store.removeCache(prefix: "playlists.fresh")
        return playlist
    }

    // MARK: Search

    /// True if a search (100 units) still fits in today's quota with the reserve left over.
    public var canSearch: Bool {
        ledger.remaining >= YouTubeClient.Cost.search + Self.searchReserve
    }

    /// 100 units for a query not searched in the last 24 hours, plus 1 for metadata; free when cached.
    public func search(_ query: String, pageToken: String? = nil) async throws -> Page<Video> {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = "search.\(normalized).\(pageToken ?? "")"
        let ids: Page<String>
        if let cached: Page<String> = try store.cached(key, now: now()) {
            ids = cached
        } else {
            guard canSearch else { throw YouTubeError.quotaExceeded }
            ids = try await client.searchVideoIDs(query: normalized, pageToken: pageToken)
            try store.cache(ids, for: key, ttl: TTL.search, now: now())
        }
        let known = try store.videos(ids: ids.items)
        let missing = ids.items.filter { id in !known.contains { $0.id == id } }
        if !missing.isEmpty {
            try store.upsert(try await client.videos(ids: missing), inFeed: false, now: now())
        }
        return Page(items: try store.videos(ids: ids.items), nextPageToken: ids.nextPageToken)
    }

    private func cachedPage<Item: Codable & Sendable>(
        _ key: String, ttl: TimeInterval, forceRefresh: Bool, fetch: () async throws -> Page<Item>
    ) async throws -> Page<Item> {
        if !forceRefresh, let cached: Page<Item> = try store.cached(key, now: now()) { return cached }
        let page = try await fetch()
        try store.cache(page, for: key, ttl: ttl, now: now())
        return page
    }
}
