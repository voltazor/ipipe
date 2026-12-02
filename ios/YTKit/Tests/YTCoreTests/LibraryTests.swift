import Foundation
import Testing
@testable import YTCore

@Suite struct YouTubeClientTests {
    @Test func subscriptionsFollowPagesAndCostOneUnitEach() async throws {
        let h = try Harness { request in
            request.query("pageToken") == nil
                ? .init(body: Fixtures.subscriptions(["UCaaa", "UCbbb"], nextPageToken: "p2"))
                : .init(body: Fixtures.subscriptions(["UCccc"]))
        }
        let channels = try await h.client.subscriptions()
        #expect(channels.map(\.id) == ["UCaaa", "UCbbb", "UCccc"])
        #expect(channels[0].title == "Channel UCaaa")
        #expect(h.ledger.usedToday == 2)
        let first = try #require(h.transport.requests.first)
        #expect(first.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
        #expect(first.query("mine") == "true")
        #expect(first.query("maxResults") == "50")
    }

    @Test func videosAreBatchedByFiftyAndDecoded() async throws {
        let h = try Harness { Fixtures.videosReply(for: $0) }
        let ids = (0..<120).map { String(format: "v%010d", $0) }
        let videos = try await h.client.videos(ids: ids)
        #expect(videos.map(\.id) == ids)
        #expect(h.transport.requests.count == 3)
        #expect(h.ledger.usedToday == 3)
        let video = videos[0]
        #expect(video.durationSeconds == 3723)
        #expect(video.viewCount == 1234)
        #expect(video.likeCount == 56)
        #expect(video.channelID == "UCaaa")
        #expect(video.thumbnailURL?.absoluteString.hasSuffix("mqdefault.jpg") == true)
        #expect(video.liveState == .none)
    }

    @Test func writesCostFiftyUnitsAndSendTheRightBody() async throws {
        let comment = #"{"id":"c1","snippet":{"authorDisplayName":"Me","textDisplay":"Nice","likeCount":0,"publishedAt":"2026-03-10T12:00:00Z"}}"#
        let h = try Harness { request in
            switch request.url!.lastPathComponent {
            case "rate": .init(status: 204)
            case "commentThreads": .init(body: #"{"id":"t1","snippet":{"topLevelComment":\#(comment),"totalReplyCount":0}}"#)
            default: .init(body: comment)
            }
        }
        try await h.client.rate(videoID: "vid00000001", rating: .like)
        #expect(h.ledger.usedToday == 50)
        let rate = try #require(h.transport.requests.last)
        #expect(rate.httpMethod == "POST")
        #expect(rate.query("rating") == "like")

        let posted = try await h.client.postComment(videoID: "vid00000001", text: "Nice")
        #expect(posted.id == "c1")
        #expect(posted.text == "Nice")
        let body = try JSONSerialization.jsonObject(with: try #require(h.transport.requests.last?.httpBody)) as? [String: Any]
        let snippet = body?["snippet"] as? [String: Any]
        #expect(snippet?["videoId"] as? String == "vid00000001")
        #expect(((snippet?["topLevelComment"] as? [String: Any])?["snippet"] as? [String: Any])?["textOriginal"] as? String == "Nice")

        let reply = try await h.client.postReply(parentID: "c1", text: "Thanks")
        #expect(reply.id == "c1")
        #expect(h.ledger.usedToday == 150)
    }

    @Test func commentThreadsDecodeWithReplyCounts() async throws {
        let h = try Harness { _ in
            .init(body: """
                {"nextPageToken":"n2","items":[{"id":"t1","snippet":{"totalReplyCount":3,"topLevelComment":{"id":"c1","snippet":{
                "authorDisplayName":"Ann","authorProfileImageUrl":"https://yt3.ggpht.com/a","textDisplay":"First!","likeCount":12,
                "publishedAt":"2026-03-09T10:00:00.123Z"}}}}]}
                """)
        }
        let page = try await h.client.commentThreads(videoID: "vid00000001")
        #expect(page.nextPageToken == "n2")
        #expect(page.items == [Comment(id: "c1", authorName: "Ann", authorAvatarURL: URL(string: "https://yt3.ggpht.com/a"), text: "First!",
                                       likeCount: 12, publishedAt: Timestamps.parse("2026-03-09T10:00:00.123Z")!, replyCount: 3)])
    }

    @Test func googleErrorsAreMapped() async throws {
        func failing(_ reason: String, status: Int = 403) throws -> Harness {
            try Harness { _ in .init(status: status, body: #"{"error":{"code":\#(status),"message":"Nope","errors":[{"reason":"\#(reason)"}]}}"#) }
        }
        let quota = try failing("quotaExceeded")
        await #expect(throws: YouTubeError.quotaExceeded) { try await quota.client.rating(videoID: "v") }
        #expect(quota.ledger.remaining == 0)
        // With the ledger exhausted, nothing more is sent.
        await #expect(throws: YouTubeError.quotaExceeded) { try await quota.client.rating(videoID: "v") }
        #expect(quota.transport.requests.count == 1)

        let disabled = try failing("commentsDisabled")
        await #expect(throws: YouTubeError.commentsDisabled) { try await disabled.client.commentThreads(videoID: "v") }

        let other = try failing("videoNotFound", status: 404)
        await #expect(throws: YouTubeError.api(status: 404, reason: "videoNotFound", message: "Nope")) { try await other.client.rate(videoID: "v", rating: .like) }
    }

    @Test func unauthorizedResponseRefreshesTheTokenAndRetriesOnce() async throws {
        let h = try Harness { request in
            if request.url!.host == "oauth2.googleapis.com" { return .init(body: #"{"access_token":"access-2","expires_in":3600}"#) }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer access-2"
                ? .init(body: #"{"items":[{"rating":"like"}]}"#)
                : .init(status: 401, body: #"{"error":{"message":"Invalid Credentials"}}"#)
        }
        #expect(try await h.client.rating(videoID: "v") == .like)
        #expect(h.transport.requests.map { $0.url!.host! } == ["www.googleapis.com", "oauth2.googleapis.com", "www.googleapis.com"])
        #expect(h.ledger.usedToday == 1)
    }
}

@Suite struct LibraryTests {
    /// Two subscribed channels: UCaaa has a working RSS feed, UCbbb's feed is broken.
    static func feedHarness() throws -> Harness {
        try Harness { request in
            switch request.url!.path {
            case "/youtube/v3/subscriptions":
                return .init(body: Fixtures.subscriptions(["UCaaa", "UCbbb"]))
            case "/feeds/videos.xml":
                guard request.query("channel_id") == "UCaaa" else { return .init(status: 404) }
                if request.value(forHTTPHeaderField: "If-None-Match") == "\"tag1\"" { return .init(status: 304) }
                let entries = [("fresh000001", "2026-03-09T10:00:00+00:00"), ("fresh000002", "2026-03-01T10:00:00+00:00"), ("ancient0001", "2025-06-01T10:00:00+00:00")]
                return .init(body: Fixtures.rss(channel: "UCaaa", entries: entries), headers: ["ETag": "\"tag1\""])
            case "/youtube/v3/playlistItems":
                return .init(body: #"{"items":[{"contentDetails":{"videoId":"fallback001"}}]}"#)
            case "/youtube/v3/videos":
                let channel = request.query("id")!.contains("fallback") ? "UCbbb" : "UCaaa"
                return Fixtures.videosReply(for: request, channel: channel)
            default:
                return .init(status: 500)
            }
        }
    }

    @Test func feedRefreshUsesRSSAndSpendsAlmostNoQuota() async throws {
        let h = try Self.feedHarness()
        let summary = try await h.library.refreshFeed()

        // RSS for both channels, API fallback only for the broken one; the 9-month-old entry is ignored.
        #expect(summary == FeedRefreshSummary(newVideos: 3, failedChannels: 0, skipped: false))
        #expect(Set(h.library.feed().map(\.id)) == ["fresh000001", "fresh000002", "fallback001"])
        #expect(h.transport.requests(to: "/feeds/videos.xml").count == 2)
        #expect(h.transport.requests(to: "/playlistItems").map { $0.query("playlistId") } == ["UUbbb"])
        #expect(h.transport.requests(to: "/videos").count == 1)
        #expect(h.ledger.usedToday == 3) // subscriptions + playlistItems + videos
    }

    @Test func feedRefreshRecognisesShortsIncludingOnesStoredEarlier() async throws {
        let h = try Harness { request in
            switch request.url!.path {
            case "/youtube/v3/subscriptions": return .init(body: Fixtures.subscriptions(["UCaaa"]))
            case "/feeds/videos.xml":
                return .init(body: Fixtures.rss(channel: "UCaaa", entries: [("video000001", "2026-03-09T10:00:00+00:00"), ("short000001", "2026-03-08T10:00:00+00:00"), ("short000002", "2026-03-07T10:00:00+00:00")]))
            case "/youtube/v3/videos": return Fixtures.videosReply(for: request)
            default: return .init(status: 500)
            }
        }
        // Stored by a version of the app that did not know about Shorts.
        let old = Video(id: "short000002", channelID: "UCaaa", channelTitle: "C", title: "T", publishedAt: h.clock.now.addingTimeInterval(-86_400))
        try h.store.upsert([old], inFeed: true)

        _ = try await h.library.refreshFeed()
        #expect(h.library.feed().count == 3)
        #expect(h.library.feed(includeShorts: false).map(\.id) == ["video000001"])
    }

    @Test func feedRefreshIsThrottledAndIncremental() async throws {
        let h = try Self.feedHarness()
        _ = try await h.library.refreshFeed()
        let before = h.transport.requests.count

        #expect(try await h.library.refreshFeed().skipped)
        #expect(h.transport.requests.count == before)

        h.clock.advance(16 * 60)
        let again = try await h.library.refreshFeed()
        #expect(again.newVideos == 0)
        // Conditional RSS request for UCaaa (304), fallback for UCbbb, and no videos.list because nothing is new.
        #expect(h.transport.requests(to: "/feeds/videos.xml").last { $0.query("channel_id") == "UCaaa" }?.value(forHTTPHeaderField: "If-None-Match") == "\"tag1\"")
        #expect(h.transport.requests(to: "/videos").count == 1)
        #expect(h.transport.requests(to: "/subscriptions").count == 1)
        #expect(h.ledger.usedToday == 4)
    }

    @Test func subscriptionsAreCachedForADay() async throws {
        let h = try Self.feedHarness()
        #expect(try await h.library.subscriptions().count == 2)
        h.clock.advance(23 * 3600)
        _ = try await h.library.subscriptions()
        #expect(h.transport.requests(to: "/subscriptions").count == 1)
        h.clock.advance(2 * 3600)
        _ = try await h.library.subscriptions()
        #expect(h.transport.requests(to: "/subscriptions").count == 2)
        _ = try await h.library.subscriptions(forceRefresh: true)
        #expect(h.transport.requests(to: "/subscriptions").count == 3)
    }

    @Test func subscribingUpdatesTheListAndBringsKnownVideosIntoTheFeed() async throws {
        let h = try Harness { request in
            switch (request.httpMethod ?? "GET", request.url!.path) {
            case ("POST", "/youtube/v3/subscriptions"): return .init(body: "{}")
            case ("DELETE", "/youtube/v3/subscriptions"): return .init(status: 204)
            case ("GET", "/youtube/v3/subscriptions"):
                return request.query("forChannelId") == nil
                    ? .init(body: Fixtures.subscriptions(["UCaaa", "UCccc"]))
                    : .init(body: #"{"items":[{"id":"sub-b"}]}"#)
            case (_, "/feeds/videos.xml"):
                guard request.query("channel_id") == "UCbbb" else { return .init(body: Fixtures.rss(channel: "UCaaa", entries: [])) }
                if request.value(forHTTPHeaderField: "If-None-Match") != nil { return .init(status: 304) }
                return .init(body: Fixtures.rss(channel: "UCbbb", entries: [("seen0000001", "2026-03-09T10:00:00+00:00")]), headers: ["ETag": "\"b\""])
            default: return .init(status: 500)
            }
        }
        _ = try await h.library.refreshFeed()
        #expect(try await !h.library.isSubscribed(channelID: "UCbbb"))
        // As stored by opening the channel's page before subscribing.
        let seen = Video(id: "seen0000001", channelID: "UCbbb", channelTitle: "B", title: "T", publishedAt: h.clock.now.addingTimeInterval(-86_400))
        try h.store.upsert([seen], inFeed: false)

        // Twice: subscribing again must not be defeated by the RSS state of the first time.
        for _ in 0..<2 {
            let used = h.ledger.usedToday
            try await h.library.subscribe(to: Channel(id: "UCbbb", title: "channel ucbbb"))
            #expect(h.ledger.usedToday == used + 50)
            let insert = try #require(h.transport.requests.last)
            let body = try JSONSerialization.jsonObject(with: try #require(insert.httpBody)) as? [String: Any]
            let resource = (body?["snippet"] as? [String: Any])?["resourceId"] as? [String: Any]
            #expect(resource?["kind"] as? String == "youtube#channel")
            #expect(resource?["channelId"] as? String == "UCbbb")
            #expect(try await h.library.subscriptions().map(\.id) == ["UCaaa", "UCbbb", "UCccc"])
            #expect(try await !h.library.refreshFeed().skipped)
            #expect(h.library.feed().map(\.id) == ["seen0000001"])

            try await h.library.unsubscribe(channelID: "UCbbb")
            #expect(h.ledger.usedToday == used + 101)
            #expect(h.transport.requests.last?.httpMethod == "DELETE")
            #expect(h.transport.requests.last?.query("id") == "sub-b")
            #expect(try await !h.library.isSubscribed(channelID: "UCbbb"))
            #expect(h.library.feed(channelID: "UCbbb").isEmpty)
        }
    }

    @Test func subscriptionChangesAlreadyMadeElsewhereCountAsDone() async throws {
        let h = try Harness { request in
            request.httpMethod == "POST"
                ? .init(status: 400, body: #"{"error":{"message":"Exists","errors":[{"reason":"subscriptionDuplicate"}]}}"#)
                : .init(body: #"{"items":[]}"#)
        }
        try await h.library.subscribe(to: Channel(id: "UCaaa", title: "A"))
        #expect(try h.store.channels().map(\.id) == ["UCaaa"])
        try await h.library.unsubscribe(channelID: "UCaaa")
        #expect(try h.store.channels().isEmpty)
        #expect(!h.transport.requests.contains { $0.httpMethod == "DELETE" })
    }

    @Test func failedSubscribeLeavesTheListAlone() async throws {
        let h = try Harness { _ in
            .init(status: 403, body: #"{"error":{"message":"No","errors":[{"reason":"subscriptionForbidden"}]}}"#)
        }
        await #expect(throws: YouTubeError.self) { try await h.library.subscribe(to: Channel(id: "UCaaa", title: "A")) }
        #expect(try h.store.channels().isEmpty)
    }

    @Test func channelUploadsPageThroughEverythingWithoutShorts() async throws {
        func entry(_ id: String, _ day: String) -> String {
            #"{"id":"i-\#(id)","contentDetails":{"videoId":"\#(id)","videoPublishedAt":"\#(day)T10:00:00Z"}}"#
        }
        let uploads = [
            "": #"{"items":[\#(entry("s1", "2026-03-09")),\#(entry("s2", "2026-03-09"))],"nextPageToken":"u2"}"#,
            "u2": #"{"items":[\#(entry("s3", "2026-03-09")),\#(entry("long1", "2026-03-09"))],"nextPageToken":"u3"}"#,
            "u3": #"{"items":[\#(entry("long2", "2026-03-09"))]}"#,
        ]
        let shorts = [
            "": #"{"items":[\#(entry("s1", "2026-03-09")),\#(entry("s2", "2026-03-09"))],"nextPageToken":"h2"}"#,
            "h2": #"{"items":[\#(entry("s3", "2026-03-01"))],"nextPageToken":"h3"}"#, // older than the uploads: h3 is not needed
        ]
        let h = try Harness { request in
            guard request.url!.path.hasSuffix("playlistItems") else { return Fixtures.videosReply(for: request) }
            let pages = request.query("playlistId") == "UUSHaaa" ? shorts : uploads
            guard let body = pages[request.query("pageToken") ?? ""] else { return .init(status: 500) }
            return .init(body: body)
        }
        let channel = Channel(id: "UCaaa", title: "A")
        let first = try await h.library.channelUploads(of: channel, includeShorts: false)
        #expect(first.items.map(\.id) == ["long1"]) // The first page held only Shorts.
        #expect(first.nextPageToken == "u3")
        #expect(h.transport.requests.filter { $0.query("playlistId") == "UUSHaaa" }.count == 2)
        let second = try await h.library.channelUploads(of: channel, pageToken: "u3", includeShorts: false)
        #expect(second.items.map(\.id) == ["long2"])
        #expect(second.nextPageToken == nil)
        #expect(try await h.library.channelUploads(of: channel, includeShorts: true).items.map(\.id) == ["s1", "s2"])
    }

    @Test(arguments: [404, 400]) func channelUploadsSurviveWithoutAShortsList(status: Int) async throws {
        let h = try Harness { request in
            guard request.url!.path.hasSuffix("playlistItems") else { return Fixtures.videosReply(for: request) }
            return request.query("playlistId") == "UUSHaaa"
                ? .init(status: status, body: #"{"error":{"message":"No","errors":[{"reason":"playlistNotFound"}]}}"#)
                : .init(body: #"{"items":[{"id":"i1","contentDetails":{"videoId":"long1"}},{"id":"i2","contentDetails":{"videoId":"rss-short"}}]}"#)
        }
        let channel = Channel(id: "UCaaa", title: "A")
        _ = try await h.library.channelUploads(of: channel, includeShorts: true)
        try h.store.markShorts(["rss-short"])
        #expect(try await h.library.channelUploads(of: channel, includeShorts: false).items.map(\.id) == ["long1"])
    }

    @Test func videoDetailsAndRatingComeFromCacheWhileFresh() async throws {
        let h = try Harness { request in
            request.url!.path.hasSuffix("getRating") ? .init(body: #"{"items":[{"rating":"none"}]}"#) : Fixtures.videosReply(for: request)
        }
        #expect(try await h.library.video(id: "vid00000001")?.title == "Title vid00000001")
        #expect(try await h.library.video(id: "vid00000001") != nil)
        #expect(try await h.library.rating(videoID: "vid00000001") == .none)
        #expect(try await h.library.rating(videoID: "vid00000001") == .none)
        #expect(h.ledger.usedToday == 2)

        try await h.library.rate(videoID: "vid00000001", rating: .like)
        #expect(try await h.library.rating(videoID: "vid00000001") == .like) // from cache, no extra read
        #expect(h.ledger.usedToday == 52)

        h.clock.advance(7 * 3600)
        _ = try await h.library.video(id: "vid00000001")
        #expect(h.transport.requests(to: "/videos").count == 2)
    }

    @Test func searchIsCachedPerQueryAndGuardedByTheReserve() async throws {
        let h = try Harness { request in
            request.url!.path.hasSuffix("/search")
                ? .init(body: #"{"nextPageToken":"s2","items":[{"id":{"videoId":"found000001"}},{"id":{"videoId":"found000002"}}]}"#)
                : Fixtures.videosReply(for: request)
        }
        let page = try await h.library.search("  Swift Concurrency ")
        #expect(page.items.map(\.id) == ["found000001", "found000002"])
        #expect(page.nextPageToken == "s2")
        #expect(h.transport.requests(to: "/search").first?.query("q") == "swift concurrency")
        #expect(h.ledger.usedToday == 101)

        _ = try await h.library.search("swift concurrency")
        #expect(h.ledger.usedToday == 101)
        #expect(h.library.feed().isEmpty) // search results never leak into the subscriptions feed

        h.ledger.record(9_350) // 549 left: enough for the call itself, not for call + reserve
        #expect(!h.library.canSearch)
        await #expect(throws: YouTubeError.quotaExceeded) { try await h.library.search("something else") }
        #expect(try await h.library.search("swift concurrency").items.count == 2) // cached results still work
    }

    @Test func postingACommentInvalidatesTheCachedThread() async throws {
        let comment = #"{"id":"c1","snippet":{"authorDisplayName":"Me","textDisplay":"Hi","publishedAt":"2026-03-10T12:00:00Z"}}"#
        let h = try Harness { request in
            request.httpMethod == "POST"
                ? .init(body: #"{"id":"t1","snippet":{"topLevelComment":\#(comment)}}"#)
                : .init(body: #"{"items":[{"id":"t1","snippet":{"topLevelComment":\#(comment)}}]}"#)
        }
        _ = try await h.library.comments(videoID: "v")
        _ = try await h.library.comments(videoID: "v")
        #expect(h.transport.requests.count == 1)
        #expect(try await h.library.postComment(videoID: "v", text: "Hi").text == "Hi")
        _ = try await h.library.comments(videoID: "v")
        #expect(h.transport.requests.count == 3)
    }
}

@Suite struct PlaylistTests {
    static let playlistsBody = """
    {"items":[{"id":"PL1","snippet":{"title":"Later","thumbnails":{"medium":{"url":"https://i.ytimg.com/pl1.jpg"}}},
    "contentDetails":{"itemCount":3},"status":{"privacyStatus":"private"}}]}
    """

    @Test func ownPlaylistsAreCachedAndRefetchedAfterAnAdd() async throws {
        let h = try Harness { request in
            switch (request.httpMethod ?? "GET", request.url!.lastPathComponent) {
            case ("POST", _): .init(body: "{}")
            default: .init(body: PlaylistTests.playlistsBody)
            }
        }
        let playlists = try await h.library.playlists()
        #expect(playlists == [Playlist(id: "PL1", title: "Later", itemCount: 3, thumbnailURL: URL(string: "https://i.ytimg.com/pl1.jpg"), privacy: "private")])
        #expect(h.transport.requests.first?.query("mine") == "true")
        _ = try await h.library.playlists()
        #expect(h.transport.requests.count == 1)

        try await h.library.add(videoID: "vid00000001", to: playlists[0])
        #expect(h.ledger.usedToday == 51)
        let insert = try #require(h.transport.requests.last)
        #expect(insert.httpMethod == "POST")
        #expect(insert.url!.path.hasSuffix("playlistItems"))
        let body = try JSONSerialization.jsonObject(with: try #require(insert.httpBody)) as? [String: Any]
        let snippet = body?["snippet"] as? [String: Any]
        #expect(snippet?["playlistId"] as? String == "PL1")
        #expect((snippet?["resourceId"] as? [String: Any])?["videoId"] as? String == "vid00000001")
        #expect((snippet?["resourceId"] as? [String: Any])?["kind"] as? String == "youtube#video")

        _ = try await h.library.playlists()
        #expect(h.transport.requests(to: "playlists").count == 2)
    }

    @Test func playlistVideosFetchIDsThenMissingMetadataInOrder() async throws {
        let h = try Harness { request in
            request.url!.path.hasSuffix("playlistItems")
                ? .init(body: #"{"items":[{"id":"i1","contentDetails":{"videoId":"vb"}},{"id":"i2","contentDetails":{"videoId":"va"}},{"id":"i3","contentDetails":{"videoId":"vb"}}],"nextPageToken":"p2"}"#)
                : Fixtures.videosReply(for: request)
        }
        let page = try await h.library.playlistVideos(playlistID: "PL1")
        #expect(page.items.map(\.itemID) == ["i1", "i2", "i3"])
        #expect(page.items.map(\.video.id) == ["vb", "va", "vb"])
        #expect(page.nextPageToken == "p2")
        #expect(h.transport.requests(to: "playlistItems").first?.query("playlistId") == "PL1")
        _ = try await h.library.playlistVideos(playlistID: "PL1")
        #expect(h.transport.requests.count == 2) // cached
        #expect(h.library.feed().isEmpty)
    }

    @Test func likedVideosUseMyRatingAndAreInvalidatedByRating() async throws {
        let h = try Harness { request in
            switch request.url!.lastPathComponent {
            case "rate": .init(status: 204)
            default: .init(body: #"{"items":[\#(Fixtures.videoItem("liked1"))]}"#)
            }
        }
        let page = try await h.library.playlistVideos(playlistID: Playlist.likedID)
        #expect(page.items.map(\.video.id) == ["liked1"])
        #expect(h.transport.requests.first?.query("myRating") == "like")
        #expect(h.transport.requests.count == 1) // metadata came with the list
        try await h.library.rate(videoID: "other", rating: .like)
        _ = try await h.library.playlistVideos(playlistID: Playlist.likedID)
        #expect(h.transport.requests(to: "videos").count == 2)
    }

    @Test func removingDeletesThePlaylistItemOrTheLike() async throws {
        let h = try Harness { request in
            switch request.httpMethod ?? "GET" {
            case "GET": request.url!.path.hasSuffix("playlistItems")
                ? .init(body: #"{"items":[{"id":"item1","contentDetails":{"videoId":"va"}}]}"#)
                : Fixtures.videosReply(for: request)
            default: .init(status: 204)
            }
        }
        let playlist = Playlist(id: "PL1", title: "Later")
        let item = try #require(try await h.library.playlistVideos(playlistID: "PL1").items.first)
        try await h.library.remove(item, from: playlist)
        let delete = try #require(h.transport.requests.last)
        #expect(delete.httpMethod == "DELETE")
        #expect(delete.query("id") == "item1")
        _ = try await h.library.playlistVideos(playlistID: "PL1")
        #expect(h.transport.requests(to: "playlistItems").count == 3) // list, delete, list again

        try await h.library.remove(item, from: .liked)
        let unlike = try #require(h.transport.requests.last)
        #expect(unlike.url!.path.hasSuffix("videos/rate"))
        #expect(unlike.query("rating") == "none")
        #expect(h.ledger.usedToday == 2 + 50 + 1 + 50) // list + metadata, delete, list (metadata cached), unlike
    }

    @Test func markingWatchedAndUnwatched() throws {
        let store = try Store(path: nil)
        let video = Video(id: "v1", channelID: "UCaaa", channelTitle: "C", title: "T", publishedAt: Date(), durationSeconds: 600)
        try store.setWatched(video, true)
        #expect(try store.watchProgress()["v1"] == 1)
        #expect(try store.history().map(\.video.id) == ["v1"])
        #expect(try store.resumePosition(videoID: "v1") == nil)
        try store.setWatched(video, false)
        #expect(try store.watchProgress()["v1"] == 0)
    }

    @Test func channelInfoIsDecodedAndCachedForADay() async throws {
        let h = try Harness { _ in
            .init(body: #"{"items":[{"id":"UCaaa","snippet":{"title":"Chan","description":"About","customUrl":"@chan"},"statistics":{"subscriberCount":"1200","hiddenSubscriberCount":false,"videoCount":"42"}}]}"#)
        }
        let info = try #require(try await h.library.channelInfo(id: "UCaaa"))
        #expect(info == ChannelInfo(id: "UCaaa", title: "Chan", handle: "@chan", description: "About", subscriberCount: 1200, videoCount: 42))
        #expect(h.transport.requests.first?.query("id") == "UCaaa")
        _ = try await h.library.channelInfo(id: "UCaaa")
        #expect(h.transport.requests.count == 1)
    }

    @Test func createdPlaylistIsPrivate() async throws {
        let h = try Harness { _ in
            .init(body: #"{"id":"PL9","snippet":{"title":"New"},"status":{"privacyStatus":"private"}}"#)
        }
        let playlist = try await h.library.createPlaylist(title: "New")
        #expect(playlist.id == "PL9")
        let body = try JSONSerialization.jsonObject(with: try #require(h.transport.requests.last?.httpBody)) as? [String: Any]
        #expect((body?["status"] as? [String: Any])?["privacyStatus"] as? String == "private")
        #expect((body?["snippet"] as? [String: Any])?["title"] as? String == "New")
        #expect(h.ledger.usedToday == 50)
    }
}

@Suite struct MediaServerTests {
    static func job(_ state: String, playable: Bool, error: String = "null") -> String {
        """
        {"videoId":"aqz-KE-bpKQ","state":"\(state)","playable":\(playable),"progress":0.4,"durationSeconds":635.0,"availableSeconds":250.5,
        "sizeBytes":3000000000,"height":1080,"playlistUrl":"/v1/videos/aqz-KE-bpKQ/hls/index.m3u8","error":\(error),
        "createdAt":"2026-11-12T00:00:46.739543651Z","lastAccessedAt":"2026-11-12T00:00:52.096899663Z"}
        """
    }

    func client(_ transport: FakeTransport) -> MediaServerClient {
        MediaServerClient(baseURL: URL(string: "https://home.tail1234.ts.net")!, token: "secret", transport: transport)
    }

    @Test func preparePollsUntilPlayable() async throws {
        let replies = [Self.job("queued", playable: false), Self.job("downloading", playable: false), Self.job("downloading", playable: true)]
        let counter = Counter()
        let transport = FakeTransport { _ in .init(status: 202, body: replies[min(counter.next(), replies.count - 1)]) }
        let seen = Seen()
        let job = try await client(transport).prepareUntilPlayable(videoID: "aqz-KE-bpKQ", pollInterval: .milliseconds(1)) { seen.add($0.state) }

        #expect(job.playable)
        #expect(job.sizeBytes == 3_000_000_000)
        #expect(seen.states == [.queued, .downloading, .downloading])
        #expect(transport.requests.map(\.httpMethod) == ["POST", "GET", "GET"])
        #expect(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer secret" })
        #expect(transport.requests[0].url?.absoluteString == "https://home.tail1234.ts.net/v1/videos/aqz-KE-bpKQ/prepare")
        #expect(client(transport).playlistURL(for: job).absoluteString == "https://home.tail1234.ts.net/v1/videos/aqz-KE-bpKQ/hls/index.m3u8")
    }

    @Test func downloadWaitsUntilTheServerHasTheWholeVideo() async throws {
        let replies = [Self.job("downloading", playable: true), Self.job("ready", playable: true)]
        let counter = Counter()
        let transport = FakeTransport { _ in .init(body: replies[min(counter.next(), replies.count - 1)]) }
        let job = try await client(transport).prepareUntilReady(videoID: "aqz-KE-bpKQ", pollInterval: .milliseconds(1))
        #expect(job.state == .ready)
        #expect(transport.requests.map(\.httpMethod) == ["POST", "GET"])

        let request = client(transport).downloadRequest(videoID: "aqz-KE-bpKQ")
        #expect(request.url?.absoluteString == "https://home.tail1234.ts.net/v1/videos/aqz-KE-bpKQ/download")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func jobCarriesTheVideoNameWhenTheServerKnowsIt() async throws {
        let named = Self.job("ready", playable: true).replacingOccurrences(of: #""height":1080,"#, with: #""height":1080,"title":"Big Buck Bunny","channelTitle":"Blender","#)
        let withName = try await client(FakeTransport { _ in .init(body: named) }).job(videoID: "aqz-KE-bpKQ")
        #expect(withName.title == "Big Buck Bunny")
        #expect(withName.channelTitle == "Blender")

        // A server from before the name was stored.
        let withoutName = try await client(FakeTransport { _ in .init(body: Self.job("ready", playable: true)) }).job(videoID: "aqz-KE-bpKQ")
        #expect(withoutName.title == nil)
    }

    @Test func failedJobThrowsItsErrorCode() async throws {
        let transport = FakeTransport { _ in .init(body: Self.job("failed", playable: false, error: #"{"code":"unavailable","message":"Private video"}"#)) }
        await #expect(throws: ServerError.jobFailed(code: "unavailable", message: "Private video")) {
            _ = try await client(transport).prepareUntilPlayable(videoID: "aqz-KE-bpKQ")
        }
    }

    @Test func serverErrorsCarryTheEnvelope() async throws {
        let unauthorized = FakeTransport { _ in .init(status: 401, body: #"{"error":{"code":"unauthorized","message":"Missing or invalid bearer token"}}"#) }
        await #expect(throws: ServerError.api(status: 401, code: "unauthorized", message: "Missing or invalid bearer token")) {
            _ = try await client(unauthorized).health()
        }
        let offline = FakeTransport { _ in throw URLError(.cannotConnectToHost) }
        await #expect(throws: ServerError.self) { _ = try await client(offline).videos() }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = -1
    func next() -> Int { lock.withLock { value += 1; return value } }
}

final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ServerJob.State] = []
    func add(_ state: ServerJob.State) { lock.withLock { recorded.append(state) } }
    var states: [ServerJob.State] { lock.withLock { recorded } }
}
