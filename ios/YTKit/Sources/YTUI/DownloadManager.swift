import Foundation
import Observation
import YTCore

/// Saves videos from the media server into the app's own storage, as one MP4 file each.
///
/// A download has two stages: the server fetches the video from YouTube (the app polls, so it has to be
/// running), then the file is transferred by a background URLSession, which carries on while the app is
/// suspended.
@MainActor @Observable
public final class DownloadManager {
    public enum Progress: Equatable {
        /// The server is still fetching the video; the value is its progress.
        case onServer(Double)
        case transferring(Double)
        case failed(String)
    }

    /// Downloads that are under way or have failed, by video ID.
    public private(set) var active: [String: Progress] = [:]
    /// Finished and unfinished downloads, newest first.
    public private(set) var records: [DownloadRecord] = []

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let delegate: TransferDelegate
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private var waiting: [String: Task<Void, Never>] = [:]

    public init(store: Store, folder: URL, configuration: URLSessionConfiguration = DownloadManager.defaultConfiguration) {
        self.store = store
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true // Can be fetched again; no reason to fill iCloud backups with video.
        var mutableFolder = folder
        try? mutableFolder.setResourceValues(values)

        delegate = TransferDelegate(folder: folder)
        delegate.handler = { [weak self] event in self?.handle(event) }
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        reload()
        // Transfers that outlived the previous run of the app are still in the session; anything else
        // unfinished was lost in the server stage and is dropped.
        Task {
            let running = Set(await session.allTasks.compactMap(\.taskDescription))
            for record in records where !record.completed {
                if running.contains(record.id) {
                    if active[record.id] == nil { active[record.id] = .transferring(0) }
                } else if waiting[record.id] == nil, active[record.id] == nil {
                    discard(record.id)
                }
            }
            reload()
        }
    }

    public nonisolated static var defaultConfiguration: URLSessionConfiguration {
        #if os(iOS)
        let configuration = URLSessionConfiguration.background(withIdentifier: (Bundle.main.bundleIdentifier ?? "ipipe") + ".downloads")
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return configuration
        #else
        return .default
        #endif
    }

    /// The saved file, if the video has been downloaded completely.
    public func localFile(for videoID: String) -> URL? {
        guard records.contains(where: { $0.id == videoID && $0.completed }) else { return nil }
        let url = fileURL(videoID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func download(_ video: Video, from server: MediaServerClient?) {
        guard localFile(for: video.id) == nil, waiting[video.id] == nil else { return }
        if case .transferring = active[video.id] { return }
        guard let server else {
            active[video.id] = .failed(ServerError.notConfigured.errorDescription ?? "")
            return
        }
        try? store.saveDownload(DownloadRecord(video: video, sizeBytes: 0, completed: false))
        active[video.id] = .onServer(0)
        reload()
        waiting[video.id] = Task { [weak self] in
            do {
                _ = try await server.prepareUntilReady(videoID: video.id) { job in
                    await MainActor.run { self?.active[video.id] = .onServer(job.progress) }
                }
                guard let self, !Task.isCancelled else { return }
                let task = self.session.downloadTask(with: server.downloadRequest(videoID: video.id))
                task.taskDescription = video.id
                task.resume()
                self.active[video.id] = .transferring(0)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.active[video.id] = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            self?.waiting[video.id] = nil
        }
    }

    /// Cancels a running download or deletes a finished one.
    public func remove(_ videoID: String) {
        waiting.removeValue(forKey: videoID)?.cancel()
        Task {
            for task in await session.allTasks where task.taskDescription == videoID { task.cancel() }
        }
        discard(videoID)
        reload()
    }

    public var totalBytes: Int64 {
        records.reduce(0) { $0 + $1.sizeBytes }
    }

    private func discard(_ videoID: String) {
        active[videoID] = nil
        try? store.deleteDownload(videoID: videoID)
        try? FileManager.default.removeItem(at: fileURL(videoID))
    }

    private func fileURL(_ videoID: String) -> URL {
        folder.appendingPathComponent("\(videoID).mp4")
    }

    private func reload() {
        records = (try? store.downloads()) ?? []
    }

    private func handle(_ event: TransferDelegate.Event) {
        switch event {
        case .progress(let id, let fraction):
            // A late progress report must not resurrect a download that was cancelled or has finished.
            if case .transferring = active[id] { active[id] = .transferring(fraction) }
        case .finished(let id, let bytes):
            guard var record = records.first(where: { $0.id == id }) else {
                try? FileManager.default.removeItem(at: fileURL(id)) // Removed while the transfer was finishing.
                return
            }
            record.sizeBytes = bytes
            record.completed = true
            try? store.saveDownload(record)
            active[id] = nil
            reload()
        case .failed(let id, let message):
            guard records.contains(where: { $0.id == id }) else { return }
            active[id] = .failed(message)
        }
    }
}

/// URLSession calls this on its own queue; results are passed on to the main actor.
private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case progress(String, Double)
        case finished(String, Int64)
        case failed(String, String)
    }

    private let folder: URL
    private let lock = NSLock()
    private var lastReported: [String: Double] = [:]
    /// Set once, before the session exists.
    var handler: (@MainActor @Sendable (Event) -> Void)?

    init(folder: URL) {
        self.folder = folder
    }

    private func send(_ event: Event) {
        Task { @MainActor [handler] in handler?(event) }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard let id = downloadTask.taskDescription, totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let worthReporting = lock.withLock {
            guard fraction - (lastReported[id] ?? -1) >= 0.01 else { return false }
            lastReported[id] = fraction
            return true
        }
        if worthReporting { send(.progress(id, fraction)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        // The temporary file is gone when this method returns, so it is moved here and now.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            send(.failed(id, status == 409 ? "The server has not finished fetching this video." : "Media server error \(status)"))
            return
        }
        let target = folder.appendingPathComponent("\(id).mp4")
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            let bytes = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
            send(.finished(id, bytes))
        } catch {
            send(.failed(id, error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        lock.withLock { lastReported[id] = nil }
        guard let error, (error as? URLError)?.code != .cancelled else { return }
        send(.failed(id, error.localizedDescription))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in BackgroundTransfers.finishedEvents() }
    }
}

/// Hand-over point for the completion handler iOS gives the app when it wakes it for finished transfers.
@MainActor
enum BackgroundTransfers {
    static var completionHandler: (() -> Void)?

    static func finishedEvents() {
        completionHandler?()
        completionHandler = nil
    }
}
