import Foundation
import Testing
import YTCore
@testable import YTUI

/// Plays the media server for both the status calls and the file transfer.
final class StubServer: URLProtocol, @unchecked Sendable {
    /// Status code and body for a request path. Set by each test before use.
    nonisolated(unsafe) static var routes: [String: (status: Int, body: Data)] = [:]
    static let lock = NSLock()

    static func set(_ path: String, status: Int = 200, body: Data) {
        lock.withLock { routes[path] = (status, body) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let reply = Self.lock.withLock { Self.routes[request.url!.path] } ?? (status: 404, body: Data())
        let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer secret"
        let response = HTTPURLResponse(
            url: request.url!, statusCode: authorized ? reply.status : 401, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(reply.body.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return configuration
    }
}

struct StubTransport: HTTPTransport {
    let session = URLSession(configuration: StubServer.configuration)

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        return (data, response as! HTTPURLResponse)
    }
}

@MainActor @Suite(.serialized) struct DownloadManagerTests {
    let store = try! Store(path: nil)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ipipe-downloads-\(UUID().uuidString)")
    let server = MediaServerClient(baseURL: URL(string: "https://media.test")!, token: "secret", transport: StubTransport())

    func manager() -> DownloadManager {
        DownloadManager(store: store, folder: folder, configuration: StubServer.configuration)
    }

    func video(_ id: String) -> Video {
        Video(id: id, channelID: "UCaaa", channelTitle: "Channel", title: "Title \(id)", publishedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func serve(_ id: String, state: String = "ready", fileStatus: Int = 200, file: Data = Data(repeating: 7, count: 50_000)) {
        let job = """
            {"videoId":"\(id)","state":"\(state)","playable":true,"progress":1.0,"durationSeconds":10.0,"availableSeconds":10.0,
            "sizeBytes":50000,"height":1080,"playlistUrl":"/v1/videos/\(id)/hls/index.m3u8","error":null}
            """
        StubServer.set("/v1/videos/\(id)/prepare", body: Data(job.utf8))
        StubServer.set("/v1/videos/\(id)", body: Data(job.utf8))
        StubServer.set("/v1/videos/\(id)/download", status: fileStatus, body: file)
    }

    func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    @Test func savesTheFileAndRemembersItAcrossLaunches() async throws {
        serve("video000001")
        let downloads = manager()
        #expect(downloads.localFile(for: "video000001") == nil)

        downloads.download(video("video000001"), from: server)
        #expect(downloads.records.map(\.completed) == [false])
        try await wait("the download") { downloads.localFile(for: "video000001") != nil }

        let file = try #require(downloads.localFile(for: "video000001"))
        #expect(try Data(contentsOf: file) == Data(repeating: 7, count: 50_000))
        #expect(downloads.records == [DownloadRecord(video: video("video000001"), sizeBytes: 50_000, completed: true)])
        #expect(downloads.active.isEmpty)
        #expect(downloads.totalBytes == 50_000)

        let relaunched = manager()
        #expect(relaunched.localFile(for: "video000001") == file)
    }

    @Test func aRefusedTransferIsReportedAndLeavesNoFile() async throws {
        serve("video000002", fileStatus: 409, file: Data(#"{"error":{"code":"not_ready","message":"x"}}"#.utf8))
        let downloads = manager()
        downloads.download(video("video000002"), from: server)
        try await wait("the failure") { if case .failed = downloads.active["video000002"] { true } else { false } }

        #expect(downloads.localFile(for: "video000002") == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("video000002.mp4").path))

        // Trying again works once the server is ready.
        serve("video000002")
        downloads.download(video("video000002"), from: server)
        try await wait("the retry") { downloads.localFile(for: "video000002") != nil }
        #expect(downloads.active.isEmpty)
    }

    @Test func removingDeletesTheFile() async throws {
        serve("video000003")
        let downloads = manager()
        downloads.download(video("video000003"), from: server)
        try await wait("the download") { downloads.localFile(for: "video000003") != nil }
        let file = try #require(downloads.localFile(for: "video000003"))

        downloads.remove("video000003")
        #expect(downloads.records.isEmpty)
        #expect(downloads.localFile(for: "video000003") == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aDownloadInterruptedBeforeTheTransferIsDroppedAtLaunch() async throws {
        try store.saveDownload(DownloadRecord(video: video("video000004"), sizeBytes: 0, completed: false))
        let downloads = manager()
        try await wait("the cleanup") { downloads.records.isEmpty }
    }

    @Test func withoutAServerTheDownloadFailsAtOnce() {
        let downloads = manager()
        downloads.download(video("video000005"), from: nil)
        #expect(downloads.active["video000005"] == .failed("Set the media server address and token in Settings."))
        #expect(downloads.records.isEmpty)
    }
}
