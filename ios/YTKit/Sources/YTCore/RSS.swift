import Foundation

public struct RSSEntry: Equatable, Sendable {
    public let videoID: String
    public let publishedAt: Date
    /// The feed links Shorts as `/shorts/<id>` and everything else as `/watch?v=<id>`.
    public let isShort: Bool

    public init(videoID: String, publishedAt: Date, isShort: Bool = false) {
        self.videoID = videoID
        self.publishedAt = publishedAt
        self.isShort = isShort
    }
}

/// Parser for YouTube's public per-channel Atom feed (`/feeds/videos.xml?channel_id=…`), which lists the
/// channel's 15 newest uploads and costs no API quota.
enum RSSParser {
    static func entries(from data: Data) -> [RSSEntry]? {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        return parser.parse() ? delegate.entries : nil
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var entries: [RSSEntry] = []
        private var inEntry = false
        private var text = ""
        private var videoID: String?
        private var published: Date?
        private var isShort = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            if name == "entry" {
                inEntry = true
                videoID = nil
                published = nil
                isShort = false
            } else if inEntry, name == "link", attributes["rel"] == "alternate", attributes["href"]?.contains("/shorts/") == true {
                isShort = true
            }
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard inEntry else { return }
            switch name {
            case "yt:videoId": videoID = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case "published": published = Timestamps.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
            case "entry":
                if let videoID, let published {
                    entries.append(RSSEntry(videoID: videoID, publishedAt: published, isShort: isShort))
                }
                inEntry = false
            default: break
            }
        }
    }
}

public enum RSSResult: Equatable, Sendable {
    case entries([RSSEntry])
    /// HTTP 304: nothing new since the last fetch.
    case notModified
    /// The feed could not be fetched or parsed; the caller may fall back to the Data API.
    case failed
}

/// Fetches channel feeds with conditional requests and bounded concurrency.
public struct RSSFetcher: Sendable {
    private let transport: HTTPTransport
    private let store: Store
    private let maxConcurrent: Int

    public init(store: Store, transport: HTTPTransport = URLSessionTransport(), maxConcurrent: Int = 8) {
        self.store = store
        self.transport = transport
        self.maxConcurrent = maxConcurrent
    }

    public func fetch(channelIDs: [String]) async -> [String: RSSResult] {
        await withTaskGroup(of: (String, RSSResult).self) { group in
            var results: [String: RSSResult] = [:]
            var pending = channelIDs.makeIterator()
            func addNext() {
                if let channelID = pending.next() {
                    group.addTask { (channelID, await fetch(channelID: channelID)) }
                }
            }
            for _ in 0..<maxConcurrent { addNext() }
            for await (channelID, result) in group {
                results[channelID] = result
                addNext()
            }
            return results
        }
    }

    func fetch(channelID: String) async -> RSSResult {
        var components = URLComponents(string: "https://www.youtube.com/feeds/videos.xml")!
        components.queryItems = [URLQueryItem(name: "channel_id", value: channelID)]
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let state = try? store.feedState(channelID: channelID)
        if let etag = state?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified = state?.lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }

        guard let (data, response) = try? await transport.send(request) else { return .failed }
        if response.statusCode == 304 { return .notModified }
        guard response.statusCode == 200, let entries = RSSParser.entries(from: data) else { return .failed }
        let newState = FeedState(
            etag: response.value(forHTTPHeaderField: "ETag"),
            lastModified: response.value(forHTTPHeaderField: "Last-Modified")
        )
        try? store.setFeedState(newState, channelID: channelID)
        return .entries(entries)
    }
}
