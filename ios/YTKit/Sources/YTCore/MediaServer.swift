import Foundation

/// A job on the home media server. Mirrors the Job object in docs/api.md.
public struct ServerJob: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case queued, downloading, ready, failed
    }

    public struct Failure: Codable, Equatable, Sendable {
        public var code: String
        public var message: String
    }

    public var videoId: String
    public var state: State
    public var playable: Bool
    public var progress: Double
    public var durationSeconds: Double?
    public var availableSeconds: Double
    public var sizeBytes: Int64
    public var height: Int?
    /// Name of the video and of its channel, as the server learnt them from YouTube. Nil until extraction
    /// has finished, and for videos cached by an older server.
    public var title: String?
    public var channelTitle: String?
    public var playlistUrl: String
    public var error: Failure?

    public var id: String { videoId }
    public var isFinished: Bool { state == .ready || state == .failed }
}

public struct ServerVideoList: Codable, Sendable {
    public var videos: [ServerJob]
    public var usedBytes: Int64
    public var maxBytes: Int64
}

public struct ServerHealth: Codable, Sendable {
    public struct Cache: Codable, Sendable {
        public var usedBytes: Int64
        public var maxBytes: Int64
    }

    public var status: String
    public var ytDlpVersion: String?
    public var ffmpegVersion: String?
    public var potProviderOk: Bool
    public var cache: Cache
}

public enum ServerError: Error, Equatable, LocalizedError {
    case notConfigured
    case unreachable(String)
    case api(status: Int, code: String, message: String)
    /// The job ended in `failed`.
    case jobFailed(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Set the media server address and token in Settings."
        case .unreachable(let detail): "Media server unreachable. Check the address, and Wi-Fi or Tailscale. (\(detail))"
        case .api(let status, _, let message): status == 401 ? "The media server rejected the token." : message
        case .jobFailed(let code, let message):
            switch code {
            case "unavailable": "This video is unavailable."
            case "age_restricted": "Age-restricted videos cannot be fetched without an account."
            case "live_unsupported": "Live streams are not supported."
            case "bot_check", "extract_failed": "The server could not fetch this video. yt-dlp may need an upgrade. (\(message))"
            default: message
            }
        }
    }
}

public struct MediaServerClient: Sendable {
    public let baseURL: URL
    private let token: String
    private let transport: HTTPTransport

    public init(baseURL: URL, token: String, transport: HTTPTransport = URLSessionTransport()) {
        self.baseURL = baseURL
        self.token = token
        self.transport = transport
    }

    /// Headers the player must send with playlist and segment requests.
    public var authHeaders: [String: String] { ["Authorization": "Bearer \(token)"] }

    public func playlistURL(for job: ServerJob) -> URL {
        URL(string: job.playlistUrl, relativeTo: baseURL)!.absoluteURL
    }

    /// The whole video as one MP4 file. Answers `409 not_ready` until the job is `ready`.
    public func downloadRequest(videoID: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/videos/\(videoID)/download"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    public func prepare(videoID: String) async throws -> ServerJob {
        try await call("v1/videos/\(videoID)/prepare", method: "POST")
    }

    public func job(videoID: String) async throws -> ServerJob {
        try await call("v1/videos/\(videoID)")
    }

    public func videos() async throws -> ServerVideoList {
        try await call("v1/videos")
    }

    public func health() async throws -> ServerHealth {
        try await call("v1/health")
    }

    public func delete(videoID: String) async throws {
        _ = try await send("v1/videos/\(videoID)", method: "DELETE")
    }

    /// Asks the server for the video and polls once a second, reporting every status, until it can be played.
    /// Returns the first playable job; throws `ServerError.jobFailed` if the job fails.
    public func prepareUntilPlayable(
        videoID: String, pollInterval: Duration = .seconds(1), onUpdate: @Sendable (ServerJob) async -> Void = { _ in }
    ) async throws -> ServerJob {
        var job = try await prepare(videoID: videoID)
        while true {
            await onUpdate(job)
            if let failure = job.error, job.state == .failed {
                throw ServerError.jobFailed(code: failure.code, message: failure.message)
            }
            if job.playable { return job }
            try await Task.sleep(for: pollInterval)
            job = try await self.job(videoID: videoID)
        }
    }

    /// Asks the server for the video and polls until it is completely downloaded there.
    public func prepareUntilReady(
        videoID: String, pollInterval: Duration = .seconds(1), onUpdate: @Sendable (ServerJob) async -> Void = { _ in }
    ) async throws -> ServerJob {
        var job = try await prepare(videoID: videoID)
        while true {
            await onUpdate(job)
            if let failure = job.error, job.state == .failed {
                throw ServerError.jobFailed(code: failure.code, message: failure.message)
            }
            if job.state == .ready { return job }
            try await Task.sleep(for: pollInterval)
            job = try await self.job(videoID: videoID)
        }
    }

    private func call<Response: Decodable>(_ path: String, method: String = "GET") async throws -> Response {
        try JSONDecoder().decode(Response.self, from: try await send(path, method: method))
    }

    private func send(_ path: String, method: String) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError {
            throw ServerError.unreachable(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else {
            struct Envelope: Decodable { let error: ServerJob.Failure }
            let failure = (try? JSONDecoder().decode(Envelope.self, from: data))?.error
            throw ServerError.api(
                status: response.statusCode, code: failure?.code ?? "http_\(response.statusCode)",
                message: failure?.message ?? "Media server error \(response.statusCode)"
            )
        }
        return data
    }
}
