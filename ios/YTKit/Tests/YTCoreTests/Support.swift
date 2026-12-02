import Foundation
@testable import YTCore

/// Answers requests from a closure and remembers what was asked.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    struct Reply {
        var status = 200
        var body = ""
        var headers: [String: String] = [:]
    }

    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> Reply

    init(_ handler: @escaping @Sendable (URLRequest) throws -> Reply) {
        self.handler = handler
    }

    var requests: [URLRequest] { lock.withLock { recorded } }

    /// Requests whose URL path ends with `suffix`.
    func requests(to suffix: String) -> [URLRequest] {
        requests.filter { $0.url!.path.hasSuffix(suffix) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        let reply = try handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        return (Data(reply.body.utf8), response)
    }
}

final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: OAuthTokens?

    init(_ tokens: OAuthTokens? = nil) {
        self.tokens = tokens
    }

    func load() -> OAuthTokens? { lock.withLock { tokens } }
    func save(_ tokens: OAuthTokens?) { lock.withLock { self.tokens = tokens } }
}

/// A clock tests can move.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ iso: String = "2026-03-10T12:00:00Z") {
        current = ISO8601DateFormatter().date(from: iso)!
    }

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

extension URLRequest {
    func query(_ name: String) -> String? {
        URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    var form: [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = httpBody.map { String(decoding: $0, as: UTF8.self) }
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
}

/// A signed-in client stack over one fake transport.
struct Harness {
    let clock = TestClock()
    let store: Store
    let ledger: QuotaLedger
    let transport: FakeTransport
    let client: YouTubeClient
    let library: Library

    init(_ handler: @escaping @Sendable (URLRequest) throws -> FakeTransport.Reply) throws {
        let clock = clock
        store = try Store(path: nil)
        ledger = QuotaLedger(store: store) { clock.now }
        transport = FakeTransport(handler)
        let tokens = OAuthTokens(accessToken: "access-1", refreshToken: "refresh-1", expiresAt: clock.now.addingTimeInterval(86_400 * 365))
        let auth = GoogleAuth(clientID: "123-abc.apps.googleusercontent.com", store: MemoryTokenStore(tokens), transport: transport) { clock.now }
        client = YouTubeClient(auth: auth, ledger: ledger, transport: transport)
        library = Library(store: store, client: client, rss: RSSFetcher(store: store, transport: transport), ledger: ledger) { clock.now }
    }
}

enum Fixtures {
    static func videoItem(_ id: String, channel: String = "UCaaa", published: String = "2026-03-09T10:00:00Z", live: String = "none") -> String {
        """
        {"id":"\(id)","snippet":{"publishedAt":"\(published)","channelId":"\(channel)","channelTitle":"Channel \(channel)",
        "title":"Title \(id)","description":"About \(id)","liveBroadcastContent":"\(live)",
        "thumbnails":{"default":{"url":"https://i.ytimg.com/vi/\(id)/default.jpg"},"medium":{"url":"https://i.ytimg.com/vi/\(id)/mqdefault.jpg"}}},
        "contentDetails":{"duration":"PT1H2M3S"},"statistics":{"viewCount":"1234","likeCount":"56","commentCount":"7"}}
        """
    }

    /// Answers `videos.list` with one item per requested ID.
    static func videosReply(for request: URLRequest, channel: String = "UCaaa", published: String = "2026-03-09T10:00:00Z") -> FakeTransport.Reply {
        let ids = (request.query("id") ?? "").split(separator: ",").map(String.init)
        return .init(body: #"{"items":[\#(ids.map { videoItem($0, channel: channel, published: published) }.joined(separator: ","))]}"#)
    }

    /// Entries whose ID starts with `short` are linked the way YouTube links Shorts.
    static func rss(channel: String, entries: [(id: String, published: String)]) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
         <title>Channel</title><yt:channelId>\(channel)</yt:channelId><published>2015-01-01T00:00:00+00:00</published>
         \(entries.map { """
         <entry><id>yt:video:\($0.id)</id><yt:videoId>\($0.id)</yt:videoId><yt:channelId>\(channel)</yt:channelId>
          <title>A &amp; B</title><link rel="alternate" href="https://www.youtube.com/\($0.id.hasPrefix("short") ? "shorts/" : "watch?v=")\($0.id)"/><published>\($0.published)</published><updated>2026-03-09T11:00:00+00:00</updated>
          <media:group><media:title>A &amp; B</media:title></media:group></entry>
         """ }.joined(separator: "\n"))
        </feed>
        """
    }

    static func subscriptions(_ channels: [String], nextPageToken: String? = nil) -> String {
        let items = channels.map {
            #"{"snippet":{"title":"Channel \#($0)","resourceId":{"channelId":"\#($0)"},"thumbnails":{"default":{"url":"https://yt3.ggpht.com/\#($0)"}}}}"#
        }
        let next = nextPageToken.map { #","nextPageToken":"\#($0)""# } ?? ""
        return #"{"items":[\#(items.joined(separator: ","))]\#(next)}"#
    }
}
