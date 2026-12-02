import AVFoundation
import MediaPlayer
import Observation
import OSLog
import YTCore

/// Owns the one AVPlayer. Plays a downloaded file directly; otherwise asks the media server for the video
/// and starts as soon as the first segments exist. Keeps the lock-screen controls and the resume position
/// up to date.
@MainActor @Observable
public final class PlayerController {
    public enum Phase: Equatable {
        case idle
        /// Waiting for the server to have something playable.
        case preparing
        case playing
        case failed(String)
    }

    public private(set) var video: Video?
    public private(set) var phase: Phase = .idle
    /// Latest status of the server-side download, for the progress display.
    public private(set) var job: ServerJob?
    public private(set) var isPlaying = false
    /// True while the player is waiting for data.
    public private(set) var isBuffering = false
    /// Playback position in seconds, updated twice a second.
    public private(set) var currentTime: Double = 0
    public private(set) var speed: Float = 1
    /// True when the current video plays from a file on the phone.
    public private(set) var isLocal = false
    /// Goes up each time a video plays to its end, so that views can react to it.
    public private(set) var finishedCount = 0

    @ObservationIgnored public let player = AVPlayer()
    @ObservationIgnored private let store: Store
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    /// Builds a fresh asset for the current video, for when the player item has to be replaced.
    @ObservationIgnored private var makeAsset: (() -> AVURLAsset)?
    @ObservationIgnored private var reloads = 0
    @ObservationIgnored private var stallCheck: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "ipipe", category: "player")
    private static let maxReloads = 3

    public init(store: Store) {
        self.store = store
        observations.append(player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor in self?.playbackStateChanged() }
        })
        _ = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.savePosition() }
        }
        _ = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                if time.seconds.isFinite { self?.currentTime = time.seconds }
            }
        }
        configureRemoteCommands()
    }

    public func play(_ video: Video, server: MediaServerClient?, localFile: URL? = nil) {
        if self.video?.id == video.id, phase == .playing || phase == .preparing { return }
        stop()
        self.video = video
        phase = .preparing
        if let localFile {
            isLocal = true
            makeAsset = { AVURLAsset(url: localFile) }
            start(video, availableSeconds: .infinity)
            return
        }
        guard let server else {
            phase = .failed(ServerError.notConfigured.errorDescription ?? "")
            return
        }
        task = Task { [weak self] in
            do {
                var job = try await server.prepareUntilPlayable(videoID: video.id) { job in
                    await MainActor.run { self?.job = job }
                }
                guard let self, !Task.isCancelled else { return }
                // Playlist and segment requests need the bearer token too.
                let (url, headers) = (server.playlistURL(for: job), server.authHeaders)
                self.makeAsset = { AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]) }
                self.start(video, availableSeconds: job.availableSeconds)
                // Keep following the download so the UI can show how much is on the server.
                let startedDuringDownload = !job.isFinished
                while !job.isFinished {
                    try await Task.sleep(for: .seconds(1))
                    job = try await server.job(videoID: video.id)
                    self.job = job
                }
                if startedDuringDownload, job.state == .ready { try await self.reloadIfPlaylistIsStale() }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                // A status-poll hiccup after playback started is not worth interrupting the video for.
                if self.phase != .playing {
                    self.phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
        }
    }

    public func togglePlayPause() {
        isPlaying ? player.pause() : player.play()
    }

    /// Changes the speed now and for everything played afterwards.
    public func setSpeed(_ newSpeed: Float) {
        speed = newSpeed
        player.defaultRate = newSpeed
        if player.rate != 0 { player.rate = newSpeed }
        updateNowPlaying()
    }

    public func seek(to seconds: Double) {
        var target = max(0, seconds)
        // While the server is still downloading, only what it already has can be played.
        if let job, !job.isFinished { target = min(target, max(0, job.availableSeconds - 6)) }
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    public func skip(by seconds: Double) {
        // From the last requested position, not the player's, so that quick repeats add up.
        seek(to: min(currentTime + seconds, durationSeconds ?? .infinity))
    }

    /// Length of the current video, as far as it is known.
    public var durationSeconds: Double? {
        if let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 { return seconds }
        return job?.durationSeconds ?? video?.durationSeconds.map(Double.init)
    }

    public func stop() {
        task?.cancel()
        task = nil
        stallCheck?.cancel()
        stallCheck = nil
        diagnostics?.cancel()
        makeAsset = nil
        reloads = 0
        savePosition()
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        video = nil
        job = nil
        isLocal = false
        currentTime = 0
        phase = .idle
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func start(_ video: Video, availableSeconds: Double) {
        guard let makeAsset else { return }
        activateAudioSession()
        // Without an explicit seek a still-growing playlist could start at its live edge.
        let resume = (try? store.resumePosition(videoID: video.id)) ?? 0
        install(AVPlayerItem(asset: makeAsset()), at: min(resume, availableSeconds), playing: true)
        try? store.recordWatched(video)
        phase = .playing
        updateNowPlaying()
    }

    private func install(_ item: AVPlayerItem, at position: Double, playing: Bool) {
        itemObservation = item.observe(\.status) { [weak self] item, _ in
            let failure = item.status == .failed ? (item.error?.localizedDescription ?? "Playback failed") : nil
            Task { @MainActor in
                if let failure { self?.phase = .failed(failure) }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.itemEnded() }
        }
        player.replaceCurrentItem(with: item)
        currentTime = position
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
        if playing { player.play() }
        startWatchdog()
        startDiagnostics(item)
    }

    // DIAG: temporary, for tracking down playback that stops while the server is still downloading.
    @ObservationIgnored private var diagnostics: Task<Void, Never>?
    @ObservationIgnored private var diagnosticObservers: [NSObjectProtocol] = []

    private func startDiagnostics(_ item: AVPlayerItem) {
        diagnostics?.cancel()
        diagnosticObservers.forEach { NotificationCenter.default.removeObserver($0) }
        let center = NotificationCenter.default
        diagnosticObservers = [
            center.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: .main) { _ in
                if let e = item.errorLog()?.events.last {
                    print("[diag] ERRORLOG code=\(e.errorStatusCode) domain=\(e.errorDomain) comment=\(e.errorComment ?? "-") uri=\(e.uri ?? "-")")
                }
            },
            center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { _ in print("[diag] STALLED") },
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { _ in print("[diag] ENDED") },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { note in
                print("[diag] FAILED TO END \(String(describing: note.userInfo))")
            },
        ]
        print("[diag] new item for \(video?.id ?? "-") local=\(isLocal) liveWhilePaused=\(item.canUseNetworkResourcesForLiveStreamingWhilePaused)")
        diagnostics = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, let item = self.player.currentItem else { return }
                let seekable = item.seekableTimeRanges.last.map { $0.timeRangeValue.end.seconds } ?? -1
                let loaded = item.loadedTimeRanges.last.map { $0.timeRangeValue.end.seconds } ?? -1
                let access = item.accessLog()?.events.last
                print("[diag] pos=\(String(format: "%.1f", self.player.currentTime().seconds)) seekableEnd=\(Int(seekable)) loadedEnd=\(Int(loaded)) duration=\(item.duration.seconds) tcs=\(self.player.timeControlStatus.rawValue) why=\(self.player.reasonForWaitingToPlay?.rawValue ?? "-") status=\(item.status.rawValue) job=\(self.job?.state.rawValue ?? "-") reloads=\(self.reloads) type=\(access?.playbackType ?? "-") requests=\(access?.numberOfMediaRequests ?? -1)")
            }
        }
    }

    // MARK: Recovering from a stale playlist

    // While the server is still downloading, the player follows a playlist that keeps growing, by reloading
    // it. If it ever stops doing so it is left with a shorter video than there is, and playback halts where
    // that version ends. The checks below notice that, and other ways of halting early, and start over at
    // the same position with a fresh player item, which reads the finished playlist.

    private var knowsTheWholeStream: Bool {
        guard let seconds = player.currentItem?.duration.seconds else { return false }
        return seconds.isFinite && seconds > 0 // A playlist that is still open has no duration.
    }

    /// After the server has finished: give the player time to notice, then make it.
    private func reloadIfPlaylistIsStale() async throws {
        for _ in 0..<15 {
            try await Task.sleep(for: .seconds(2))
            if knowsTheWholeStream { return }
        }
        reloadItem(playing: player.timeControlStatus != .paused, reason: "end of playlist not seen 30 s after the server finished")
    }

    private func itemEnded() {
        let position = player.currentTime().seconds
        let expected = job?.durationSeconds ?? video?.durationSeconds.map(Double.init)
        if !isLocal, let expected, position.isFinite, expected - position > 15, reloads < Self.maxReloads {
            reloadItem(playing: true, reason: "ended at \(Int(position)) s of \(Int(expected)) s")
        } else {
            savePosition(finished: true)
            finishedCount += 1
        }
    }

    /// Catches playback that has come to a halt before the end of the video, whatever the reason: stuck
    /// buffering although the data is on the server, or the player wrongly deciding that the video ends at
    /// the last piece it loaded. A fresh player item at the same position gets it going again.
    private func startWatchdog() {
        stallCheck?.cancel()
        guard !isLocal else { return }
        stallCheck = Task { [weak self] in
            var haltedFor = 0.0, healthyFor = 0.0
            let interval = 2.0
            while true {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled, self.phase == .playing, let item = self.player.currentItem else { return }
                let position = self.player.currentTime().seconds
                guard let expected = self.job?.durationSeconds ?? self.video?.durationSeconds.map(Double.init),
                      position.isFinite, expected - position > 5 else { continue }
                // Having caught up with a server that is still downloading is a legitimate wait.
                if let job = self.job, !job.isFinished, position > job.availableSeconds - 15 { continue }

                let status = self.player.timeControlStatus
                let itemEnd = item.duration.seconds
                let falseEnd = status == .paused && itemEnd.isFinite && abs(itemEnd - position) < 1.5
                if status == .waitingToPlayAtSpecifiedRate || falseEnd {
                    haltedFor += interval
                    healthyFor = 0
                } else {
                    haltedFor = 0
                    if status == .playing { healthyFor += interval }
                    if healthyFor >= 60 { self.reloads = 0 } // Earlier trouble is forgiven once playback runs again.
                }
                if haltedFor >= (falseEnd ? 4 : 8) {
                    let lastError = item.errorLog()?.events.last.map { "\($0.errorStatusCode) \($0.errorComment ?? "") \($0.uri ?? "")" } ?? "none"
                    self.reloadItem(playing: true, reason: "\(falseEnd ? "stopped" : "stuck buffering") at \(Int(position)) s of \(Int(expected)) s; last error: \(lastError)")
                    return // The new item has its own watchdog.
                }
            }
        }
    }

    private func reloadItem(playing: Bool, reason: String) {
        guard let makeAsset, phase == .playing, reloads < Self.maxReloads else { return }
        reloads += 1
        let position = player.currentTime().seconds
        log.notice("reloading player item (\(reason, privacy: .public))")
        print("[diag] RELOAD \(reason)")
        install(AVPlayerItem(asset: makeAsset()), at: position.isFinite ? position : currentTime, playing: playing)
    }

    private var duration: Double? { durationSeconds }

    private func savePosition(finished: Bool = false) {
        guard let video, phase == .playing, let duration else { return }
        let position = finished ? duration : player.currentTime().seconds
        guard position.isFinite else { return }
        try? store.setPlaybackPosition(position, duration: duration, videoID: video.id)
    }

    private func playbackStateChanged() {
        isPlaying = player.timeControlStatus != .paused
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        updateNowPlaying()
    }

    // MARK: Lock screen and Control Center

    private func activateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    private func updateNowPlaying() {
        guard let video, phase == .playing else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.channelTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime().seconds,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate,
        ]
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.remote { $0.player.play() } ?? .commandFailed }
        center.pauseCommand.addTarget { [weak self] _ in self?.remote { $0.player.pause() } ?? .commandFailed }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.remote { $0.togglePlayPause() } ?? .commandFailed }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in self?.remote { $0.skip(by: 10) } ?? .commandFailed }
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in self?.remote { $0.skip(by: -10) } ?? .commandFailed }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            return self?.remote { $0.seek(to: position) } ?? .commandFailed
        }
    }

    /// Remote command handlers are called on the main thread.
    private nonisolated func remote(_ action: @MainActor @Sendable (PlayerController) -> Void) -> MPRemoteCommandHandlerStatus {
        MainActor.assumeIsolated {
            guard video != nil else { return .noActionableNowPlayingItem }
            action(self)
            return .success
        }
    }

}
