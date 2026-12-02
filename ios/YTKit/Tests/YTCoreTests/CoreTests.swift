import Foundation
import Testing
@testable import YTCore

@Suite struct ParsingTests {
    @Test func iso8601Durations() {
        #expect(ISO8601Duration.seconds("PT1H2M3S") == 3723)
        #expect(ISO8601Duration.seconds("PT45S") == 45)
        #expect(ISO8601Duration.seconds("PT10M") == 600)
        #expect(ISO8601Duration.seconds("P1DT1S") == 86_401)
        #expect(ISO8601Duration.seconds("P0D") == 0)
        #expect(ISO8601Duration.seconds("nonsense") == nil)
    }

    @Test func timestampsWithAndWithoutFractions() {
        #expect(Timestamps.parse("2026-03-09T10:00:00Z") == Timestamps.parse("2026-03-09T10:00:00.000Z"))
        #expect(Timestamps.parse("2026-03-09T10:00:00+00:00") == Timestamps.parse("2026-03-09T10:00:00Z"))
        #expect(Timestamps.parse("yesterday") == nil)
    }

    @Test func rssFeed() {
        let xml = Fixtures.rss(channel: "UCaaa", entries: [("vid00000001", "2026-03-09T10:00:00+00:00"), ("vid00000002", "2026-03-08T10:00:00+00:00")])
        let entries = RSSParser.entries(from: Data(xml.utf8))
        #expect(entries?.map(\.videoID) == ["vid00000001", "vid00000002"])
        #expect(entries?.first?.publishedAt == Timestamps.parse("2026-03-09T10:00:00Z"))
        #expect(RSSParser.entries(from: Data("<html>not a feed".utf8)) == nil)
    }

    @Test func rssFeedMarksShorts() {
        let xml = Fixtures.rss(channel: "UCaaa", entries: [("vid00000001", "2026-03-09T10:00:00+00:00"), ("short000001", "2026-03-08T10:00:00+00:00")])
        #expect(RSSParser.entries(from: Data(xml.utf8))?.map(\.isShort) == [false, true])
    }

    @Test func recentSearchesAreNewestFirstWithoutDuplicates() {
        var list: [String] = []
        for query in ["swift", "kotlin", "  Swift ", "", "ffmpeg"] { list = RecentSearches.adding(query, to: list) }
        #expect(list == ["ffmpeg", "Swift", "kotlin"])
        #expect(RecentSearches.removing("KOTLIN", from: list) == ["ffmpeg", "Swift"])

        for number in 1...30 { list = RecentSearches.adding("query \(number)", to: list) }
        #expect(list.count == RecentSearches.limit)
        #expect(list.first == "query 30")
    }

    @Test func youTubeLinksInAllTheirForms() {
        let links = [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "https://youtu.be/dQw4w9WgXcQ?si=abc123&t=42",
            "http://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ", "youtube.com/shorts/dQw4w9WgXcQ",
            "https://www.youtube.com/live/dQw4w9WgXcQ?feature=shared", "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ",
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=PL123",
            "Look at this:\nhttps://youtu.be/dQw4w9WgXcQ  (great)", "  https://WWW.YouTube.com/watch?v=dQw4w9WgXcQ  ",
        ]
        for link in links { #expect(YouTubeLink.videoID(in: link) == "dQw4w9WgXcQ", "\(link)") }

        let others = [
            "", "hello world", "https://example.com/watch?v=dQw4w9WgXcQ", "https://www.youtube.com/@channel",
            "https://www.youtube.com/watch?v=tooshort", "https://www.youtube.com/playlist?list=PL1234567890",
            "https://notyoutube.com/watch?v=dQw4w9WgXcQ", "https://youtu.be/", "information", "dQw4w9WgXcQ",
        ]
        for text in others { #expect(YouTubeLink.videoID(in: text) == nil, "\(text)") }

        // A bare ID is only taken from text typed on purpose.
        #expect(YouTubeLink.videoID(in: " dQw4w9WgXcQ\n", allowBareID: true) == "dQw4w9WgXcQ")
        #expect(YouTubeLink.videoID(in: "twelve_chars", allowBareID: true) == nil)
        #expect(YouTubeLink.videoID(in: "two words__", allowBareID: true) == nil)
    }

    @Test func uploadsPlaylistID() {
        #expect(Channel(id: "UCabc123", title: "").uploadsPlaylistID == "UUabc123")
        #expect(Channel(id: "weird", title: "").uploadsPlaylistID == nil)
    }
}

@Suite struct OAuthTests {
    let clock = TestClock()

    func auth(_ store: MemoryTokenStore, _ transport: FakeTransport) -> GoogleAuth {
        let clock = clock
        return GoogleAuth(clientID: "123-abc.apps.googleusercontent.com", store: store, transport: transport) { clock.now }
    }

    @Test func pkceChallengeMatchesRFC7636Example() {
        #expect(GoogleAuth.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func signInExchangesTheCodeWithTheVerifier() async throws {
        let transport = FakeTransport { _ in .init(body: #"{"access_token":"A","expires_in":3600,"refresh_token":"R"}"#) }
        let store = MemoryTokenStore()
        let auth = auth(store, transport)
        let request = auth.makeAuthorizationRequest()

        #expect(request.callbackScheme == "com.googleusercontent.apps.123-abc")
        #expect(request.url.host == "accounts.google.com")
        let authQuery = URLRequest(url: request.url)
        #expect(authQuery.query("redirect_uri") == "com.googleusercontent.apps.123-abc:/oauth2redirect")
        #expect(authQuery.query("scope") == "https://www.googleapis.com/auth/youtube.force-ssl")
        #expect(authQuery.query("code_challenge") == GoogleAuth.challenge(for: request.codeVerifier))
        #expect(authQuery.query("code_challenge_method") == "S256")

        let callback = URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?state=\(request.state)&code=4/abc+def")!
        try await auth.completeSignIn(request, callbackURL: callback)

        let form = try #require(transport.requests.first).form
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code_verifier"] == request.codeVerifier)
        #expect(form["code"] == "4/abc+def")
        #expect(form["client_secret"] == nil)
        #expect(store.load() == OAuthTokens(accessToken: "A", refreshToken: "R", expiresAt: clock.now.addingTimeInterval(3600)))
        #expect(auth.isSignedIn)
    }

    @Test func callbackWithWrongStateOrDenialIsRejected() async throws {
        let auth = auth(MemoryTokenStore(), FakeTransport { _ in .init() })
        let request = auth.makeAuthorizationRequest()
        await #expect(throws: AuthError.invalidCallback("state mismatch")) {
            try await auth.completeSignIn(request, callbackURL: URL(string: "x:/oauth2redirect?state=forged&code=c")!)
        }
        await #expect(throws: AuthError.cancelled) {
            try await auth.completeSignIn(request, callbackURL: URL(string: "x:/oauth2redirect?error=access_denied")!)
        }
        #expect(!auth.isSignedIn)
    }

    @Test func tokenIsReusedUntilItNearsExpiryThenRefreshedOnce() async throws {
        let transport = FakeTransport { _ in .init(body: #"{"access_token":"A2","expires_in":3600}"#) }
        let store = MemoryTokenStore(OAuthTokens(accessToken: "A1", refreshToken: "R", expiresAt: clock.now.addingTimeInterval(600)))
        let auth = auth(store, transport)

        #expect(try await auth.validAccessToken() == "A1")
        #expect(transport.requests.isEmpty)

        clock.advance(570) // 30 seconds left
        async let first = auth.validAccessToken()
        async let second = auth.validAccessToken()
        #expect(try await [first, second] == ["A2", "A2"])
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].form["grant_type"] == "refresh_token")
        #expect(store.load()?.refreshToken == "R")
    }

    @Test func deadRefreshTokenSignsTheUserOut() async throws {
        let transport = FakeTransport { _ in .init(status: 400, body: #"{"error":"invalid_grant"}"#) }
        let store = MemoryTokenStore(OAuthTokens(accessToken: "A1", refreshToken: "R", expiresAt: clock.now))
        let auth = auth(store, transport)
        await #expect(throws: AuthError.sessionExpired) { try await auth.validAccessToken() }
        #expect(store.load() == nil)
        await #expect(throws: AuthError.notSignedIn) { try await auth.validAccessToken() }
    }
}

@Suite struct QuotaTests {
    @Test func dayRollsOverAtMidnightPacific() {
        // 07:59 UTC is 23:59 PST the previous day (winter); 08:00 UTC is midnight.
        #expect(QuotaLedger.pacificDay(ISO8601DateFormatter().date(from: "2026-01-15T07:59:00Z")!) == "2026-01-14")
        #expect(QuotaLedger.pacificDay(ISO8601DateFormatter().date(from: "2026-01-15T08:00:00Z")!) == "2026-01-15")
    }

    @Test func ledgerCountsAndResets() throws {
        let clock = TestClock("2026-01-15T07:00:00Z")
        let ledger = QuotaLedger(store: try Store(path: nil)) { clock.now }
        ledger.record(100)
        ledger.record(50)
        #expect(ledger.usedToday == 150)
        #expect(ledger.remaining == 9850)
        #expect(ledger.nextReset == ISO8601DateFormatter().date(from: "2026-01-15T08:00:00Z"))
        clock.advance(3600)
        #expect(ledger.usedToday == 0)
        ledger.markExhausted()
        #expect(ledger.remaining == 0)
    }
}

@Suite struct StoreTests {
    let store = try! Store(path: nil)
    let t0 = ISO8601DateFormatter().date(from: "2026-03-10T12:00:00Z")!

    func video(_ id: String, channel: String = "UCaaa", daysOld: Double = 1, live: LiveState = .none) -> Video {
        Video(id: id, channelID: channel, channelTitle: "C", title: "T \(id)", thumbnailURL: URL(string: "https://i.ytimg.com/\(id).jpg"),
              publishedAt: t0.addingTimeInterval(-daysOld * 86_400), durationSeconds: 60, viewCount: 5, liveState: live)
    }

    @Test func cacheEntriesExpire() throws {
        try store.cache(["a", "b"], for: "k", ttl: 60, now: t0)
        #expect(try store.cached("k", as: [String].self, now: t0.addingTimeInterval(59)) == ["a", "b"])
        #expect(try store.cached("k", as: [String].self, now: t0.addingTimeInterval(60)) == nil)
        #expect(try store.cached("missing", as: [String].self, now: t0) == nil)
    }

    @Test func cacheCanBeClearedByPrefix() throws {
        try store.cache(1, for: "comments.v1.", ttl: 60, now: t0)
        try store.cache(2, for: "comments.v1.page2", ttl: 60, now: t0)
        try store.cache(3, for: "comments.v2.", ttl: 60, now: t0)
        try store.removeCache(prefix: "comments.v1.")
        #expect(try store.cached("comments.v1.", as: Int.self, now: t0) == nil)
        #expect(try store.cached("comments.v1.page2", as: Int.self, now: t0) == nil)
        #expect(try store.cached("comments.v2.", as: Int.self, now: t0) == 3)
    }

    @Test func feedIsNewestFirstAndLimitedToSubscribedChannels() throws {
        try store.replaceChannels([Channel(id: "UCaaa", title: "A"), Channel(id: "UCbbb", title: "B")])
        try store.upsert([video("old", daysOld: 3), video("new", daysOld: 1), video("other", channel: "UCbbb", daysOld: 2)], inFeed: true)
        try store.upsert([video("gone", channel: "UCzzz")], inFeed: true)
        try store.upsert([video("searched")], inFeed: false)

        #expect(try store.feed(limit: 10).map(\.id) == ["new", "other", "old"])
        #expect(try store.feed(limit: 2).map(\.id) == ["new", "other"])
        #expect(try store.feed(limit: 10, channelID: "UCbbb").map(\.id) == ["other"])
        #expect(try store.channels().map(\.id) == ["UCaaa", "UCbbb"])
    }

    @Test func videoRoundTripsAndKeepsFeedMembershipOnUpdate() throws {
        try store.replaceChannels([Channel(id: "UCaaa", title: "A")])
        let original = video("v1")
        try store.upsert([original], inFeed: true, now: t0)
        #expect(try store.video(id: "v1")?.video == original)
        #expect(try store.video(id: "v1")?.fetchedAt == t0)

        var updated = original
        updated.viewCount = 999
        try store.upsert([updated], inFeed: false, now: t0.addingTimeInterval(10))
        #expect(try store.feed(limit: 10).map(\.viewCount) == [999])
        #expect(try store.videos(ids: ["nope", "v1"]).map(\.id) == ["v1"])
    }

    @Test func shortsCanBeLeftOutOfTheFeed() throws {
        try store.replaceChannels([Channel(id: "UCaaa", title: "A")])
        try store.upsert([video("long", daysOld: 2), video("short", daysOld: 1)], inFeed: true)
        try store.markShorts(["short", "unknown"])
        #expect(try store.feed(limit: 10).map(\.id) == ["short", "long"])
        #expect(try store.feed(limit: 10, includeShorts: false).map(\.id) == ["long"])
        #expect(try store.feed(limit: 10, channelID: "UCaaa", includeShorts: false).map(\.id) == ["long"])

        // Refreshed metadata does not clear the flag.
        try store.upsert([video("short", daysOld: 1)], inFeed: true)
        #expect(try store.feed(limit: 10, includeShorts: false).map(\.id) == ["long"])
    }

    @Test func downloadsAreListedNewestFirstAndSurviveFeedCleanup() throws {
        try store.saveDownload(DownloadRecord(video: video("first"), sizeBytes: 0, completed: false), now: t0)
        try store.saveDownload(DownloadRecord(video: video("second"), sizeBytes: 0, completed: false), now: t0.addingTimeInterval(1))
        try store.saveDownload(DownloadRecord(video: video("first"), sizeBytes: 4_000_000_000, completed: true), now: t0.addingTimeInterval(2))
        try store.deleteVideos(publishedBefore: t0.addingTimeInterval(86_400))

        let downloads = try store.downloads()
        #expect(downloads.map(\.id) == ["second", "first"]) // Finishing a download does not reorder it.
        #expect(downloads[1] == DownloadRecord(video: video("first"), sizeBytes: 4_000_000_000, completed: true))
        try store.deleteDownload(videoID: "first")
        #expect(try store.downloads().map(\.id) == ["second"])
    }

    @Test func historyIsMostRecentFirstWithProgressAndSurvivesFeedCleanup() throws {
        try store.recordWatched(video("first"), now: t0)
        try store.recordWatched(video("second"), now: t0.addingTimeInterval(60))
        try store.setPlaybackPosition(150, duration: 600, videoID: "first")
        try store.deleteVideos(publishedBefore: t0.addingTimeInterval(86_400))

        #expect(try store.history() == [
            HistoryEntry(video: video("second"), watchedAt: t0.addingTimeInterval(60), progress: nil),
            HistoryEntry(video: video("first"), watchedAt: t0, progress: 0.25),
        ])

        // Watching again moves a video to the top; refreshed details do not.
        try store.recordWatched(video("first"), now: t0.addingTimeInterval(120))
        var renamed = video("second")
        renamed.title = "Renamed"
        try store.updateHistoryDetails(renamed)
        try store.updateHistoryDetails(video("never watched"))
        #expect(try store.history().map(\.video.title) == ["T first", "Renamed"])

        try store.removeFromHistory(videoID: "first")
        #expect(try store.history().map(\.id) == ["second"])
        try store.clearHistory()
        #expect(try store.history().isEmpty)
    }

    @Test func watchProgressCoversTheHistoryOnly() throws {
        try store.recordWatched(video("a"), now: t0)
        try store.recordWatched(video("b"), now: t0)
        try store.setPlaybackPosition(30, duration: 60, videoID: "a")
        try store.setPlaybackPosition(10, duration: 60, videoID: "not in history")
        #expect(try store.watchProgress() == ["a": 0.5, "b": 0])
        try store.removeFromHistory(videoID: "a")
        #expect(try store.watchProgress() == ["b": 0])
    }

    @Test func historyKeepsOnlyTheNewestEntries() throws {
        for number in 0..<(Store.historyLimit + 5) {
            try store.recordWatched(video("v\(number)"), now: t0.addingTimeInterval(Double(number)))
        }
        let history = try store.history()
        #expect(history.count == Store.historyLimit)
        #expect(history.first?.id == "v\(Store.historyLimit + 4)")
        #expect(history.last?.id == "v5")
    }

    @Test func resumePositionIgnoresStartAndEnd() throws {
        try store.setPlaybackPosition(120, duration: 600, videoID: "mid")
        try store.setPlaybackPosition(2, duration: 600, videoID: "start")
        try store.setPlaybackPosition(595, duration: 600, videoID: "end")
        #expect(try store.resumePosition(videoID: "mid") == 120)
        #expect(try store.resumePosition(videoID: "start") == nil)
        #expect(try store.resumePosition(videoID: "end") == nil)
        #expect(try store.resumePosition(videoID: "never") == nil)
    }
}
