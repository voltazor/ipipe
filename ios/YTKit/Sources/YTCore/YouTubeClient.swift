import Foundation

public enum YouTubeError: Error, Equatable, LocalizedError {
    /// The daily Data API quota is used up (reported by Google, or predicted by the local ledger).
    case quotaExceeded
    case commentsDisabled
    case api(status: Int, reason: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .quotaExceeded: "The daily YouTube API quota is used up. It resets at midnight Pacific Time."
        case .commentsDisabled: "Comments are turned off for this video."
        case .api(_, _, let message): message
        }
    }
}

/// Thin, cache-free wrapper over the YouTube Data API v3. Every call records its quota cost in the ledger.
public final class YouTubeClient: Sendable {
    /// Quota units per call, from https://developers.google.com/youtube/v3/determine_quota_cost
    public enum Cost {
        public static let list = 1
        public static let search = 100
        public static let write = 50
    }

    private static let base = URL(string: "https://www.googleapis.com/youtube/v3/")!

    private let auth: GoogleAuth
    private let transport: HTTPTransport
    private let ledger: QuotaLedger

    public init(auth: GoogleAuth, ledger: QuotaLedger, transport: HTTPTransport = URLSessionTransport()) {
        self.auth = auth
        self.ledger = ledger
        self.transport = transport
    }

    // MARK: Reads (1 unit per request)

    /// All subscribed channels, alphabetically. One unit per 50 channels.
    public func subscriptions() async throws -> [Channel] {
        var channels: [Channel] = []
        var pageToken: String?
        repeat {
            let page: ListResponse<SubscriptionItem> = try await call(
                "subscriptions", cost: Cost.list,
                query: ["part": "snippet", "mine": "true", "maxResults": "50", "order": "alphabetical", "pageToken": pageToken]
            )
            channels += page.items.map {
                Channel(id: $0.snippet.resourceId.channelId, title: $0.snippet.title, thumbnailURL: $0.snippet.thumbnails?.best)
            }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return channels
    }

    /// The ID of the user's subscription to a channel, which is what deleting it takes. Nil if not subscribed. One unit.
    public func subscriptionID(channelID: String) async throws -> String? {
        let page: ListResponse<SubscriptionID> = try await call(
            "subscriptions", cost: Cost.list, query: ["part": "id", "mine": "true", "forChannelId": channelID]
        )
        return page.items.first?.id
    }

    /// Full metadata for the given videos, in the given order. One unit per 50 videos. Unknown IDs are dropped.
    public func videos(ids: [String]) async throws -> [Video] {
        var byID: [String: Video] = [:]
        for start in stride(from: 0, to: ids.count, by: 50) {
            let batch = ids[start..<min(start + 50, ids.count)]
            let page: ListResponse<VideoItem> = try await call(
                "videos", cost: Cost.list,
                query: ["part": "snippet,contentDetails,statistics", "id": batch.joined(separator: ","), "maxResults": "50"]
            )
            for item in page.items {
                byID[item.id] = item.video
            }
        }
        return ids.compactMap { byID[$0] }
    }

    /// IDs of a channel's latest uploads. One unit. Used when the channel's RSS feed is unavailable.
    public func latestUploadIDs(of channel: Channel, max: Int = 15) async throws -> [String] {
        guard let playlistID = channel.uploadsPlaylistID else { return [] }
        let page: ListResponse<PlaylistItem> = try await call(
            "playlistItems", cost: Cost.list,
            query: ["part": "contentDetails", "playlistId": playlistID, "maxResults": String(max)]
        )
        return page.items.map(\.contentDetails.videoId)
    }

    /// Name, handle, description and counts of one channel. One unit.
    public func channelInfo(id: String) async throws -> ChannelInfo? {
        let page: ListResponse<ChannelResource> = try await call(
            "channels", cost: Cost.list, query: ["part": "snippet,statistics", "id": id]
        )
        return page.items.first?.info
    }

    /// The signed-in user's own playlists, private ones included. One unit per 50 playlists.
    public func myPlaylists() async throws -> [Playlist] {
        var playlists: [Playlist] = []
        var pageToken: String?
        repeat {
            let page: ListResponse<PlaylistResource> = try await call(
                "playlists", cost: Cost.list,
                query: ["part": "snippet,contentDetails,status", "mine": "true", "maxResults": "50", "pageToken": pageToken]
            )
            playlists += page.items.map(\.playlist)
            pageToken = page.nextPageToken
        } while pageToken != nil
        return playlists
    }

    /// One page (up to 50) of a playlist's entries, in playlist order. One unit.
    public func playlistEntries(playlistID: String, pageToken: String? = nil) async throws -> Page<PlaylistEntry> {
        let page: ListResponse<PlaylistItem> = try await call(
            "playlistItems", cost: Cost.list,
            query: ["part": "contentDetails", "playlistId": playlistID, "maxResults": "50", "pageToken": pageToken]
        )
        return Page(
            items: page.items.map {
                PlaylistEntry(
                    itemID: $0.id ?? $0.contentDetails.videoId, videoID: $0.contentDetails.videoId,
                    publishedAt: $0.contentDetails.videoPublishedAt
                )
            },
            nextPageToken: page.nextPageToken
        )
    }

    /// One page (up to 50) of the videos the user liked, newest like first, with full metadata. One unit.
    public func likedVideos(pageToken: String? = nil) async throws -> Page<Video> {
        let page: ListResponse<VideoItem> = try await call(
            "videos", cost: Cost.list,
            query: ["part": "snippet,contentDetails,statistics", "myRating": "like", "maxResults": "50", "pageToken": pageToken]
        )
        return Page(items: page.items.map(\.video), nextPageToken: page.nextPageToken)
    }

    public func rating(videoID: String) async throws -> Rating {
        let page: ListResponse<RatingItem> = try await call("videos/getRating", cost: Cost.list, query: ["id": videoID])
        return page.items.first.flatMap { Rating(rawValue: $0.rating) } ?? .none
    }

    /// Top-level comments, most relevant first.
    public func commentThreads(videoID: String, pageToken: String? = nil) async throws -> Page<Comment> {
        let page: ListResponse<ThreadItem> = try await call(
            "commentThreads", cost: Cost.list,
            query: [
                "part": "snippet", "videoId": videoID, "maxResults": "50", "order": "relevance",
                "textFormat": "plainText", "pageToken": pageToken,
            ]
        )
        return Page(items: page.items.map(\.comment), nextPageToken: page.nextPageToken)
    }

    public func replies(parentID: String, pageToken: String? = nil) async throws -> Page<Comment> {
        let page: ListResponse<CommentItem> = try await call(
            "comments", cost: Cost.list,
            query: ["part": "snippet", "parentId": parentID, "maxResults": "50", "textFormat": "plainText", "pageToken": pageToken]
        )
        return Page(items: page.items.map(\.comment), nextPageToken: page.nextPageToken)
    }

    /// Video IDs matching a query. 100 units per page, so call it only on an explicit user action.
    public func searchVideoIDs(query: String, pageToken: String? = nil) async throws -> Page<String> {
        let page: ListResponse<SearchItem> = try await call(
            "search", cost: Cost.search,
            query: ["part": "id", "type": "video", "maxResults": "25", "q": query, "pageToken": pageToken]
        )
        return Page(items: page.items.compactMap(\.id.videoId), nextPageToken: page.nextPageToken)
    }

    // MARK: Writes (50 units each)

    public func rate(videoID: String, rating: Rating) async throws {
        _ = try await send("videos/rate", method: "POST", cost: Cost.write, query: ["id": videoID, "rating": rating.rawValue])
    }

    public func postComment(videoID: String, text: String) async throws -> Comment {
        let body = ThreadInsert(snippet: .init(videoId: videoID, topLevelComment: .init(snippet: .init(textOriginal: text))))
        let thread: ThreadItem = try await call("commentThreads", method: "POST", cost: Cost.write, query: ["part": "snippet"], body: body)
        return thread.comment
    }

    public func postReply(parentID: String, text: String) async throws -> Comment {
        let body = ReplyInsert(snippet: .init(parentId: parentID, textOriginal: text))
        let item: CommentItem = try await call("comments", method: "POST", cost: Cost.write, query: ["part": "snippet"], body: body)
        return item.comment
    }

    /// Succeeds if the user is already subscribed.
    public func subscribe(channelID: String) async throws {
        let body = SubscriptionInsert(snippet: .init(resourceId: .init(channelId: channelID)))
        do {
            _ = try await send("subscriptions", method: "POST", cost: Cost.write, query: ["part": "snippet"], body: body)
        } catch YouTubeError.api(_, "subscriptionDuplicate", _) {}
    }

    /// Takes a subscription ID, not a channel ID. Succeeds if the subscription is already gone.
    public func deleteSubscription(id: String) async throws {
        do {
            _ = try await send("subscriptions", method: "DELETE", cost: Cost.write, query: ["id": id])
        } catch YouTubeError.api(_, "subscriptionNotFound", _) {}
    }

    /// Appends a video to the end of one of the user's playlists.
    public func addToPlaylist(playlistID: String, videoID: String) async throws {
        let body = PlaylistItemInsert(snippet: .init(playlistId: playlistID, resourceId: .init(videoId: videoID)))
        _ = try await send("playlistItems", method: "POST", cost: Cost.write, query: ["part": "snippet"], body: body)
    }

    /// Removes one entry (by its playlist item ID, not the video ID) from a playlist.
    public func deletePlaylistItem(id: String) async throws {
        _ = try await send("playlistItems", method: "DELETE", cost: Cost.write, query: ["id": id])
    }

    public func createPlaylist(title: String, privacy: String = "private") async throws -> Playlist {
        let body = PlaylistInsert(snippet: .init(title: title), status: .init(privacyStatus: privacy))
        let created: PlaylistResource = try await call(
            "playlists", method: "POST", cost: Cost.write, query: ["part": "snippet,status"], body: body
        )
        return created.playlist
    }

    // MARK: Transport

    private func call<Response: Decodable>(
        _ path: String, method: String = "GET", cost: Int, query: [String: String?], body: (any Encodable)? = nil
    ) async throws -> Response {
        let data = try await send(path, method: method, cost: cost, query: query, body: body)
        return try Timestamps.decoder.decode(Response.self, from: data)
    }

    private func send(
        _ path: String, method: String, cost: Int, query: [String: String?], body: (any Encodable)? = nil
    ) async throws -> Data {
        guard ledger.remaining >= cost else { throw YouTubeError.quotaExceeded }
        var components = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.compactMapValues { $0 }.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        var (data, response) = try await perform(request, cost: cost, forceRefresh: false)
        if response.statusCode == 401 {
            // The access token was revoked or expired early; get a new one and try once more.
            (data, response) = try await perform(request, cost: 0, forceRefresh: true)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw apiError(status: response.statusCode, data: data)
        }
        return data
    }

    private func perform(_ request: URLRequest, cost: Int, forceRefresh: Bool) async throws -> (Data, HTTPURLResponse) {
        var request = request
        let token = try await auth.validAccessToken(forceRefresh: forceRefresh)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        ledger.record(cost)
        return try await transport.send(request)
    }

    private func apiError(status: Int, data: Data) -> YouTubeError {
        let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
        let reason = envelope?.error.errors?.first?.reason ?? ""
        switch reason {
        case "quotaExceeded", "dailyLimitExceeded", "rateLimitExceeded":
            ledger.markExhausted()
            return .quotaExceeded
        case "commentsDisabled":
            return .commentsDisabled
        default:
            return .api(status: status, reason: reason, message: envelope?.error.message ?? "YouTube API error \(status)")
        }
    }
}

// MARK: - Wire types

private struct ListResponse<Item: Decodable>: Decodable {
    var items: [Item] = []
    var nextPageToken: String?

    enum CodingKeys: CodingKey { case items, nextPageToken }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decodeIfPresent([Item].self, forKey: .items) ?? []
        nextPageToken = try container.decodeIfPresent(String.self, forKey: .nextPageToken)
    }
}

private struct ErrorEnvelope: Decodable {
    struct Body: Decodable {
        struct Detail: Decodable { let reason: String? }
        let message: String?
        let errors: [Detail]?
    }
    let error: Body
}

private struct Thumbnails: Decodable {
    struct Image: Decodable { let url: URL? }
    let `default`: Image?
    let medium: Image?
    let high: Image?

    /// 320x180 for videos: sharp enough for a list row without downloading the large one.
    var best: URL? { medium?.url ?? high?.url ?? `default`?.url }
}

private struct SubscriptionItem: Decodable {
    struct Snippet: Decodable {
        struct Resource: Decodable { let channelId: String }
        let title: String
        let resourceId: Resource
        let thumbnails: Thumbnails?
    }
    let snippet: Snippet
}

private struct SubscriptionID: Decodable {
    let id: String
}

private struct SubscriptionInsert: Encodable {
    struct Snippet: Encodable {
        struct Resource: Encodable {
            var kind = "youtube#channel"
            let channelId: String
        }
        let resourceId: Resource
    }
    let snippet: Snippet
}

private struct VideoItem: Decodable {
    struct Snippet: Decodable {
        let publishedAt: Date
        let channelId: String
        let channelTitle: String?
        let title: String
        let description: String?
        let thumbnails: Thumbnails?
        let liveBroadcastContent: String?
    }
    struct ContentDetails: Decodable { let duration: String? }
    struct Statistics: Decodable {
        let viewCount: String?
        let likeCount: String?
        let commentCount: String?
    }
    let id: String
    let snippet: Snippet
    let contentDetails: ContentDetails?
    let statistics: Statistics?

    var video: Video {
        Video(
            id: id, channelID: snippet.channelId, channelTitle: snippet.channelTitle ?? "", title: snippet.title,
            description: snippet.description ?? "", thumbnailURL: snippet.thumbnails?.best, publishedAt: snippet.publishedAt,
            durationSeconds: contentDetails?.duration.flatMap(ISO8601Duration.seconds),
            viewCount: statistics?.viewCount.flatMap(Int.init), likeCount: statistics?.likeCount.flatMap(Int.init),
            commentCount: statistics?.commentCount.flatMap(Int.init),
            liveState: snippet.liveBroadcastContent.flatMap(LiveState.init(rawValue:)) ?? .none
        )
    }
}

private struct PlaylistItem: Decodable {
    struct ContentDetails: Decodable {
        let videoId: String
        let videoPublishedAt: Date?
    }
    let id: String?
    let contentDetails: ContentDetails
}

private struct ChannelResource: Decodable {
    struct Snippet: Decodable {
        let title: String
        let description: String?
        let customUrl: String?
        let thumbnails: Thumbnails?
    }
    struct Statistics: Decodable {
        let subscriberCount: String?
        let hiddenSubscriberCount: Bool?
        let videoCount: String?
    }
    let id: String
    let snippet: Snippet
    let statistics: Statistics?

    var info: ChannelInfo {
        let handle = snippet.customUrl.map { $0.hasPrefix("@") ? $0 : "@" + $0 }
        return ChannelInfo(
            id: id, title: snippet.title, handle: handle, description: snippet.description ?? "",
            thumbnailURL: snippet.thumbnails?.best,
            subscriberCount: statistics?.hiddenSubscriberCount == true ? nil : statistics?.subscriberCount.flatMap(Int.init),
            videoCount: statistics?.videoCount.flatMap(Int.init)
        )
    }
}

private struct PlaylistResource: Decodable {
    struct Snippet: Decodable {
        let title: String
        let thumbnails: Thumbnails?
    }
    struct ContentDetails: Decodable { let itemCount: Int? }
    struct Status: Decodable { let privacyStatus: String? }
    let id: String
    let snippet: Snippet
    let contentDetails: ContentDetails?
    let status: Status?

    var playlist: Playlist {
        Playlist(
            id: id, title: snippet.title, itemCount: contentDetails?.itemCount ?? 0,
            thumbnailURL: snippet.thumbnails?.best, privacy: status?.privacyStatus
        )
    }
}

private struct PlaylistItemInsert: Encodable {
    struct Snippet: Encodable {
        struct Resource: Encodable {
            var kind = "youtube#video"
            let videoId: String
        }
        let playlistId: String
        let resourceId: Resource
    }
    let snippet: Snippet
}

private struct PlaylistInsert: Encodable {
    struct Snippet: Encodable { let title: String }
    struct Status: Encodable { let privacyStatus: String }
    let snippet: Snippet
    let status: Status
}

private struct RatingItem: Decodable {
    let rating: String
}

private struct SearchItem: Decodable {
    struct ID: Decodable { let videoId: String? }
    let id: ID
}

private struct CommentItem: Decodable {
    struct Snippet: Decodable {
        let authorDisplayName: String?
        let authorProfileImageUrl: URL?
        let textDisplay: String?
        let textOriginal: String?
        let likeCount: Int?
        let publishedAt: Date
    }
    let id: String
    let snippet: Snippet

    var comment: Comment { comment(replyCount: 0) }

    func comment(replyCount: Int) -> Comment {
        Comment(
            id: id, authorName: snippet.authorDisplayName ?? "", authorAvatarURL: snippet.authorProfileImageUrl,
            text: snippet.textDisplay ?? snippet.textOriginal ?? "", likeCount: snippet.likeCount ?? 0,
            publishedAt: snippet.publishedAt, replyCount: replyCount
        )
    }
}

private struct ThreadItem: Decodable {
    struct Snippet: Decodable {
        let topLevelComment: CommentItem
        let totalReplyCount: Int?
    }
    let snippet: Snippet

    var comment: Comment { snippet.topLevelComment.comment(replyCount: snippet.totalReplyCount ?? 0) }
}

private struct ThreadInsert: Encodable {
    struct Snippet: Encodable {
        struct TopLevel: Encodable {
            struct Inner: Encodable { let textOriginal: String }
            let snippet: Inner
        }
        let videoId: String
        let topLevelComment: TopLevel
    }
    let snippet: Snippet
}

private struct ReplyInsert: Encodable {
    struct Snippet: Encodable {
        let parentId: String
        let textOriginal: String
    }
    let snippet: Snippet
}
