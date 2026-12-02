import Foundation
import GRDB

/// Conditional-request state for one channel's RSS feed.
public struct FeedState: Codable, Equatable, Sendable {
    public var etag: String?
    public var lastModified: String?
}

/// A video saved on the phone. The file itself is managed by the download manager.
public struct DownloadRecord: Equatable, Identifiable, Sendable {
    public var video: Video
    public var sizeBytes: Int64
    /// False while the file is still being fetched.
    public var completed: Bool

    public init(video: Video, sizeBytes: Int64, completed: Bool) {
        self.video = video
        self.sizeBytes = sizeBytes
        self.completed = completed
    }

    public var id: String { video.id }
}

/// A video that was played in this app.
public struct HistoryEntry: Equatable, Identifiable, Sendable {
    public var video: Video
    public var watchedAt: Date
    /// How far it was watched, 0...1; nil if playback never got going.
    public var progress: Double?

    public init(video: Video, watchedAt: Date, progress: Double?) {
        self.video = video
        self.watchedAt = watchedAt
        self.progress = progress
    }

    public var id: String { video.id }
}

/// The app's local SQLite database: a cache of YouTube data, plus the watch history and the list of
/// downloaded videos, which exist only here.
public final class Store: Sendable {
    private let db: DatabaseQueue

    /// Pass `nil` for an in-memory database (tests, previews).
    public init(path: String?) throws {
        db = try path.map { try DatabaseQueue(path: $0) } ?? DatabaseQueue()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE channel (id TEXT PRIMARY KEY, title TEXT NOT NULL, thumbnailURL TEXT, position INTEGER NOT NULL);
                CREATE TABLE video (
                    id TEXT PRIMARY KEY, channelID TEXT NOT NULL, channelTitle TEXT NOT NULL, title TEXT NOT NULL,
                    description TEXT NOT NULL, thumbnailURL TEXT, publishedAt DOUBLE NOT NULL, durationSeconds INTEGER,
                    viewCount INTEGER, likeCount INTEGER, commentCount INTEGER, liveState TEXT NOT NULL,
                    inFeed INTEGER NOT NULL, fetchedAt DOUBLE NOT NULL
                );
                CREATE INDEX video_feed ON video (inFeed, publishedAt DESC);
                CREATE TABLE feedState (channelID TEXT PRIMARY KEY, etag TEXT, lastModified TEXT);
                CREATE TABLE cache (key TEXT PRIMARY KEY, value BLOB NOT NULL, expiresAt DOUBLE NOT NULL);
                CREATE TABLE quota (day TEXT PRIMARY KEY, units INTEGER NOT NULL);
                CREATE TABLE playback (videoID TEXT PRIMARY KEY, position DOUBLE NOT NULL, duration DOUBLE NOT NULL, updatedAt DOUBLE NOT NULL);
                """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                ALTER TABLE video ADD COLUMN isShort INTEGER NOT NULL DEFAULT 0;
                CREATE TABLE download (
                    videoID TEXT PRIMARY KEY, video BLOB NOT NULL, sizeBytes INTEGER NOT NULL,
                    completed INTEGER NOT NULL, createdAt DOUBLE NOT NULL
                );
                """)
        }
        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                CREATE TABLE history (videoID TEXT PRIMARY KEY, video BLOB NOT NULL, watchedAt DOUBLE NOT NULL);
                CREATE INDEX history_recent ON history (watchedAt DESC);
                """)
        }
        try migrator.migrate(db)
    }

    // MARK: Channels

    /// Replaces the subscription list, keeping the given order.
    public func replaceChannels(_ channels: [Channel]) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM channel")
            for (position, channel) in channels.enumerated() {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO channel (id, title, thumbnailURL, position) VALUES (?, ?, ?, ?)",
                    arguments: [channel.id, channel.title, channel.thumbnailURL?.absoluteString, position]
                )
            }
        }
    }

    public func channels() throws -> [Channel] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM channel ORDER BY position").map { row in
                Channel(id: row["id"], title: row["title"], thumbnailURL: (row["thumbnailURL"] as String?).flatMap(URL.init(string:)))
            }
        }
    }

    // MARK: Videos

    /// Inserts or updates videos. A video that is already part of the feed stays in it.
    public func upsert(_ videos: [Video], inFeed: Bool, now: Date = Date()) throws {
        try db.write { db in
            for video in videos {
                try db.execute(
                    sql: """
                        INSERT INTO video (id, channelID, channelTitle, title, description, thumbnailURL, publishedAt,
                            durationSeconds, viewCount, likeCount, commentCount, liveState, inFeed, fetchedAt)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT (id) DO UPDATE SET
                            channelID = excluded.channelID, channelTitle = excluded.channelTitle, title = excluded.title,
                            description = excluded.description, thumbnailURL = excluded.thumbnailURL,
                            publishedAt = excluded.publishedAt, durationSeconds = excluded.durationSeconds,
                            viewCount = excluded.viewCount, likeCount = excluded.likeCount,
                            commentCount = excluded.commentCount, liveState = excluded.liveState,
                            inFeed = MAX(inFeed, excluded.inFeed), fetchedAt = excluded.fetchedAt
                        """,
                    arguments: [
                        video.id, video.channelID, video.channelTitle, video.title, video.description,
                        video.thumbnailURL?.absoluteString, video.publishedAt.timeIntervalSince1970, video.durationSeconds,
                        video.viewCount, video.likeCount, video.commentCount, video.liveState.rawValue, inFeed,
                        now.timeIntervalSince1970,
                    ]
                )
            }
        }
    }

    /// Puts stored videos into the feed, such as ones first seen on a channel page or in a search.
    public func addToFeed(_ ids: [String], publishedAfter date: Date) throws {
        guard !ids.isEmpty else { return }
        try db.write { db in
            try db.execute(
                sql: "UPDATE video SET inFeed = 1 WHERE publishedAt >= ? AND id IN (\(databaseQuestionMarks(count: ids.count)))",
                arguments: [date.timeIntervalSince1970] + StatementArguments(ids)
            )
        }
    }

    /// Takes a channel's videos out of the feed and forgets its RSS state, so that subscribing again
    /// reads the whole RSS feed instead of only what changed.
    public func resetFeed(channelID: String) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE video SET inFeed = 0 WHERE channelID = ?", arguments: [channelID])
            try db.execute(sql: "DELETE FROM feedState WHERE channelID = ?", arguments: [channelID])
        }
    }

    /// Flags videos as Shorts. IDs that are not stored are ignored.
    public func markShorts(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try db.write { db in
            try db.execute(
                sql: "UPDATE video SET isShort = 1 WHERE id IN (\(databaseQuestionMarks(count: ids.count)))",
                arguments: StatementArguments(ids)
            )
        }
    }

    /// Which of the given videos are flagged as Shorts.
    public func shortIDs(among ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return try db.read { db in
            try Set(String.fetchAll(
                db, sql: "SELECT id FROM video WHERE isShort AND id IN (\(databaseQuestionMarks(count: ids.count)))",
                arguments: StatementArguments(ids)
            ))
        }
    }

    /// Newest first. Only videos of channels that are still subscribed. `channelID` narrows it to one channel.
    public func feed(limit: Int, channelID: String? = nil, includeShorts: Bool = true) throws -> [Video] {
        try db.read { db in
            let shorts = includeShorts ? "" : "AND NOT isShort"
            let rows = if let channelID {
                try Row.fetchAll(
                    db, sql: "SELECT * FROM video WHERE inFeed \(shorts) AND channelID = ? ORDER BY publishedAt DESC LIMIT ?",
                    arguments: [channelID, limit]
                )
            } else {
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM video WHERE inFeed \(shorts) AND channelID IN (SELECT id FROM channel)
                        ORDER BY publishedAt DESC LIMIT ?
                        """,
                    arguments: [limit]
                )
            }
            return rows.map(Self.video)
        }
    }

    /// The video and when its metadata was fetched.
    public func video(id: String) throws -> (video: Video, fetchedAt: Date)? {
        try db.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM video WHERE id = ?", arguments: [id]).map { row in
                (Self.video(row), Date(timeIntervalSince1970: row["fetchedAt"]))
            }
        }
    }

    public func videos(ids: [String]) throws -> [Video] {
        guard !ids.isEmpty else { return [] }
        let found = try db.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM video WHERE id IN (\(databaseQuestionMarks(count: ids.count)))",
                arguments: StatementArguments(ids)
            ).map(Self.video)
        }
        let byID = Dictionary(found.map { ($0.id, $0) }) { first, _ in first }
        return ids.compactMap { byID[$0] }
    }

    /// Feed videos that were live or upcoming when last fetched before `before`, so their metadata is stale.
    public func staleLiveVideoIDs(before: Date, limit: Int) throws -> [String] {
        try db.read { db in
            try String.fetchAll(
                db, sql: "SELECT id FROM video WHERE inFeed AND liveState != 'none' AND fetchedAt < ? ORDER BY publishedAt DESC LIMIT ?",
                arguments: [before.timeIntervalSince1970, limit]
            )
        }
    }

    public func deleteVideos(publishedBefore date: Date) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM video WHERE publishedAt < ?", arguments: [date.timeIntervalSince1970])
        }
    }

    private static func video(_ row: Row) -> Video {
        Video(
            id: row["id"], channelID: row["channelID"], channelTitle: row["channelTitle"], title: row["title"],
            description: row["description"], thumbnailURL: (row["thumbnailURL"] as String?).flatMap(URL.init(string:)),
            publishedAt: Date(timeIntervalSince1970: row["publishedAt"]), durationSeconds: row["durationSeconds"],
            viewCount: row["viewCount"], likeCount: row["likeCount"], commentCount: row["commentCount"],
            liveState: LiveState(rawValue: row["liveState"]) ?? .none
        )
    }

    // MARK: RSS state

    public func feedState(channelID: String) throws -> FeedState? {
        try db.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM feedState WHERE channelID = ?", arguments: [channelID]).map {
                FeedState(etag: $0["etag"], lastModified: $0["lastModified"])
            }
        }
    }

    public func setFeedState(_ state: FeedState, channelID: String) throws {
        try db.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO feedState (channelID, etag, lastModified) VALUES (?, ?, ?)",
                arguments: [channelID, state.etag, state.lastModified]
            )
        }
    }

    // MARK: Expiring cache

    public func cached<Value: Decodable>(_ key: String, as type: Value.Type = Value.self, now: Date = Date()) throws -> Value? {
        let data = try db.read { db in
            try Data.fetchOne(
                db, sql: "SELECT value FROM cache WHERE key = ? AND expiresAt > ?",
                arguments: [key, now.timeIntervalSince1970]
            )
        }
        return data.flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    public func cache<Value: Encodable>(_ value: Value, for key: String, ttl: TimeInterval, now: Date = Date()) throws {
        let data = try JSONEncoder().encode(value)
        try db.write { db in
            try db.execute(sql: "DELETE FROM cache WHERE expiresAt <= ?", arguments: [now.timeIntervalSince1970])
            try db.execute(
                sql: "INSERT OR REPLACE INTO cache (key, value, expiresAt) VALUES (?, ?, ?)",
                arguments: [key, data, now.addingTimeInterval(ttl).timeIntervalSince1970]
            )
        }
    }

    public func removeCache(prefix: String) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM cache WHERE substr(key, 1, ?) = ?", arguments: [prefix.count, prefix])
        }
    }

    // MARK: Quota

    public func quotaUnits(day: String) throws -> Int {
        try db.read { db in
            try Int.fetchOne(db, sql: "SELECT units FROM quota WHERE day = ?", arguments: [day]) ?? 0
        }
    }

    public func addQuotaUnits(_ units: Int, day: String) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM quota WHERE day != ?", arguments: [day])
            try db.execute(
                sql: "INSERT INTO quota (day, units) VALUES (?, ?) ON CONFLICT (day) DO UPDATE SET units = units + excluded.units",
                arguments: [day, units]
            )
        }
    }

    // MARK: Watch history

    /// How many videos the history keeps.
    public static let historyLimit = 500

    /// Puts the video at the top of the history.
    public func recordWatched(_ video: Video, now: Date = Date()) throws {
        let data = try JSONEncoder().encode(video)
        try db.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO history (videoID, video, watchedAt) VALUES (?, ?, ?)",
                arguments: [video.id, data, now.timeIntervalSince1970]
            )
            try db.execute(
                sql: "DELETE FROM history WHERE videoID NOT IN (SELECT videoID FROM history ORDER BY watchedAt DESC LIMIT ?)",
                arguments: [Self.historyLimit]
            )
        }
    }

    /// Replaces the stored details of a video that is in the history, without moving it.
    public func updateHistoryDetails(_ video: Video) throws {
        let data = try JSONEncoder().encode(video)
        try db.write { db in
            try db.execute(sql: "UPDATE history SET video = ? WHERE videoID = ?", arguments: [data, video.id])
        }
    }

    /// Most recently watched first.
    public func history(limit: Int = Store.historyLimit) throws -> [HistoryEntry] {
        try db.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT history.video, history.watchedAt, playback.position, playback.duration
                    FROM history LEFT JOIN playback ON playback.videoID = history.videoID
                    ORDER BY history.watchedAt DESC LIMIT ?
                    """,
                arguments: [limit]
            ).compactMap { row in
                guard let video = try? JSONDecoder().decode(Video.self, from: row["video"] as Data) else { return nil }
                var progress: Double?
                if let position = row["position"] as Double?, let duration = row["duration"] as Double?, duration > 0 {
                    progress = min(1, max(0, position / duration))
                }
                return HistoryEntry(video: video, watchedAt: Date(timeIntervalSince1970: row["watchedAt"]), progress: progress)
            }
        }
    }

    /// How far each video in the history was watched (0...1), by video ID; 0 if playback never got going.
    public func watchProgress() throws -> [String: Double] {
        try db.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT history.videoID, playback.position, playback.duration
                    FROM history LEFT JOIN playback ON playback.videoID = history.videoID
                    """
            )
            var result: [String: Double] = [:]
            for row in rows {
                var progress = 0.0
                if let position = row["position"] as Double?, let duration = row["duration"] as Double?, duration > 0 {
                    progress = min(1, max(0, position / duration))
                }
                result[row["videoID"]] = progress
            }
            return result
        }
    }

    /// Marks a video as watched to the end (putting it at the top of the history), or as not watched
    /// (forgetting how far it got; it stays in the history).
    public func setWatched(_ video: Video, _ watched: Bool, now: Date = Date()) throws {
        if watched {
            try recordWatched(video, now: now)
            let duration = Double(max(video.durationSeconds ?? 1, 1))
            try setPlaybackPosition(duration, duration: duration, videoID: video.id, now: now)
        } else {
            try db.write { db in
                try db.execute(sql: "DELETE FROM playback WHERE videoID = ?", arguments: [video.id])
            }
        }
    }

    public func removeFromHistory(videoID: String) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM history WHERE videoID = ?", arguments: [videoID])
        }
    }

    public func clearHistory() throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM history")
        }
    }

    // MARK: Downloads

    /// Newest first.
    public func downloads() throws -> [DownloadRecord] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM download ORDER BY createdAt DESC").compactMap { row in
                guard let video = try? JSONDecoder().decode(Video.self, from: row["video"] as Data) else { return nil }
                return DownloadRecord(video: video, sizeBytes: row["sizeBytes"], completed: row["completed"])
            }
        }
    }

    /// Inserts or replaces the record for `record.video`.
    public func saveDownload(_ record: DownloadRecord, now: Date = Date()) throws {
        let video = try JSONEncoder().encode(record.video)
        try db.write { db in
            try db.execute(
                sql: """
                    INSERT INTO download (videoID, video, sizeBytes, completed, createdAt) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (videoID) DO UPDATE SET
                        video = excluded.video, sizeBytes = excluded.sizeBytes, completed = excluded.completed
                    """,
                arguments: [record.video.id, video, record.sizeBytes, record.completed, now.timeIntervalSince1970]
            )
        }
    }

    public func deleteDownload(videoID: String) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM download WHERE videoID = ?", arguments: [videoID])
        }
    }

    // MARK: Playback position

    /// Where to resume, or nil if the video was never started or was watched to the end.
    public func resumePosition(videoID: String) throws -> Double? {
        try db.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT position, duration FROM playback WHERE videoID = ?", arguments: [videoID]) else {
                return nil
            }
            let position: Double = row["position"]
            let duration: Double = row["duration"]
            return position > 5 && position < duration - 10 ? position : nil
        }
    }

    public func setPlaybackPosition(_ position: Double, duration: Double, videoID: String, now: Date = Date()) throws {
        try db.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO playback (videoID, position, duration, updatedAt) VALUES (?, ?, ?, ?)",
                arguments: [videoID, position, duration, now.timeIntervalSince1970]
            )
        }
    }
}
