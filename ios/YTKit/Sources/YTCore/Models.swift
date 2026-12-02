import Foundation

public struct Channel: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var thumbnailURL: URL?

    public init(id: String, title: String, thumbnailURL: URL? = nil) {
        self.id = id
        self.title = title
        self.thumbnailURL = thumbnailURL
    }

    /// Every channel has an "uploads" playlist whose ID is the channel ID with the `UC` prefix replaced by `UU`.
    public var uploadsPlaylistID: String? {
        id.hasPrefix("UC") ? "UU" + id.dropFirst(2) : nil
    }

    /// The channel's Shorts, newest first. YouTube does not document this one (`UUSH`), and it does not
    /// exist for a channel without Shorts, so nothing may depend on it being there.
    var shortsPlaylistID: String? {
        id.hasPrefix("UC") ? "UUSH" + id.dropFirst(2) : nil
    }
}

/// What a channel page shows above the videos.
public struct ChannelInfo: Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    /// `@name`, if the channel has one.
    public var handle: String?
    public var description: String
    public var thumbnailURL: URL?
    /// Nil when the channel hides it.
    public var subscriberCount: Int?
    public var videoCount: Int?

    public init(
        id: String, title: String, handle: String? = nil, description: String = "", thumbnailURL: URL? = nil,
        subscriberCount: Int? = nil, videoCount: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.handle = handle
        self.description = description
        self.thumbnailURL = thumbnailURL
        self.subscriberCount = subscriberCount
        self.videoCount = videoCount
    }
}

public enum LiveState: String, Codable, Sendable {
    case none, live, upcoming
}

public struct Video: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var channelID: String
    public var channelTitle: String
    public var title: String
    public var description: String
    public var thumbnailURL: URL?
    public var publishedAt: Date
    public var durationSeconds: Int?
    public var viewCount: Int?
    public var likeCount: Int?
    public var commentCount: Int?
    public var liveState: LiveState

    public init(
        id: String, channelID: String, channelTitle: String, title: String, description: String = "",
        thumbnailURL: URL? = nil, publishedAt: Date, durationSeconds: Int? = nil, viewCount: Int? = nil,
        likeCount: Int? = nil, commentCount: Int? = nil, liveState: LiveState = .none
    ) {
        self.id = id
        self.channelID = channelID
        self.channelTitle = channelTitle
        self.title = title
        self.description = description
        self.thumbnailURL = thumbnailURL
        self.publishedAt = publishedAt
        self.durationSeconds = durationSeconds
        self.viewCount = viewCount
        self.likeCount = likeCount
        self.commentCount = commentCount
        self.liveState = liveState
    }
}

/// A YouTube playlist. The user's own playlists come from the API; "Liked videos" is built in.
public struct Playlist: Codable, Hashable, Identifiable, Sendable {
    /// The ID YouTube gives the signed-in user's liked videos.
    public static let likedID = "LL"
    public static let liked = Playlist(id: likedID, title: "Liked videos")

    public var id: String
    public var title: String
    public var itemCount: Int?
    public var thumbnailURL: URL?
    /// `public`, `unlisted` or `private`; nil for built-in lists.
    public var privacy: String?

    public init(id: String, title: String, itemCount: Int? = nil, thumbnailURL: URL? = nil, privacy: String? = nil) {
        self.id = id
        self.title = title
        self.itemCount = itemCount
        self.thumbnailURL = thumbnailURL
        self.privacy = privacy
    }

    /// Whether videos can be added to it. Liked videos change only by rating.
    public var acceptsVideos: Bool { id != Self.likedID }
}

/// One entry of a playlist page. A playlist can hold the same video twice, so entries are told apart
/// by `itemID`; for liked videos it is the video ID.
public struct PlaylistEntry: Codable, Hashable, Sendable {
    public var itemID: String
    public var videoID: String
    /// When the video was published, if YouTube said.
    public var publishedAt: Date?

    public init(itemID: String, videoID: String, publishedAt: Date? = nil) {
        self.itemID = itemID
        self.videoID = videoID
        self.publishedAt = publishedAt
    }
}

/// A playlist entry with the video's details.
public struct PlaylistVideo: Codable, Hashable, Identifiable, Sendable {
    public var itemID: String
    public var video: Video
    public var id: String { itemID }

    public init(itemID: String, video: Video) {
        self.itemID = itemID
        self.video = video
    }
}

public enum Rating: String, Codable, Sendable {
    case like, dislike, none
}

public struct Comment: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var authorName: String
    public var authorAvatarURL: URL?
    public var text: String
    public var likeCount: Int
    public var publishedAt: Date
    /// Number of replies; always 0 for a reply.
    public var replyCount: Int

    public init(
        id: String, authorName: String, authorAvatarURL: URL? = nil, text: String,
        likeCount: Int = 0, publishedAt: Date, replyCount: Int = 0
    ) {
        self.id = id
        self.authorName = authorName
        self.authorAvatarURL = authorAvatarURL
        self.text = text
        self.likeCount = likeCount
        self.publishedAt = publishedAt
        self.replyCount = replyCount
    }
}

public struct Page<Item: Codable & Sendable>: Codable, Sendable {
    public var items: [Item]
    public var nextPageToken: String?

    public init(items: [Item], nextPageToken: String? = nil) {
        self.items = items
        self.nextPageToken = nextPageToken
    }
}

enum ISO8601Duration {
    /// Seconds in a YouTube `contentDetails.duration` value such as `PT1H2M3S` or `P1DT2H`.
    static func seconds(_ text: String) -> Int? {
        guard text.hasPrefix("P") else { return nil }
        var total = 0
        var number = ""
        var inTime = false
        for character in text.dropFirst() {
            if character == "T" {
                inTime = true
            } else if character.isNumber {
                number.append(character)
            } else {
                guard let value = Int(number) else { return nil }
                number = ""
                switch (character, inTime) {
                case ("W", false): total += value * 604_800
                case ("D", false): total += value * 86_400
                case ("H", true): total += value * 3_600
                case ("M", true): total += value * 60
                case ("S", true): total += value
                default: return nil
                }
            }
        }
        return number.isEmpty ? total : nil
    }
}

enum Timestamps {
    /// YouTube sends timestamps with and without fractional seconds.
    static func parse(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = parse(text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad timestamp \(text)"))
            }
            return date
        }
        return decoder
    }()
}
