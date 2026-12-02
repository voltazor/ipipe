import Foundation
import Observation
import SwiftUI
import YTCore

public enum BackgroundMode: String, CaseIterable, Identifiable, Sendable {
    /// Keep the audio going when the app is backgrounded or the screen locks.
    case audio
    /// Shrink into Picture in Picture when the app is backgrounded.
    case pictureInPicture

    public var id: String { rawValue }
    var label: String { self == .audio ? "Audio only" : "Picture in Picture" }
}

public struct ServerSettings: Equatable, Sendable {
    public var baseURL = ""
    public var token = ""
}

/// App-wide state and the objects the screens share.
@MainActor @Observable
public final class AppModel {
    public let library: Library
    public let player: PlayerController
    public let downloads: DownloadManager
    @ObservationIgnored private let auth: GoogleAuth
    @ObservationIgnored private let serverToken = KeychainItem<String>(service: AppModel.keychainService, account: "media-server-token")
    @ObservationIgnored private let defaults = UserDefaults.standard

    public private(set) var isSignedIn: Bool
    /// Whether the player covers the screen or sits collapsed above the tab bar. Only matters while a video is loaded.
    public var playerExpanded = false
    /// Where the collapsed player belongs, in screen coordinates; reported by the tabs.
    public var miniPlayerFrame = CGRect.zero
    /// How far each video in the history was watched (0...1), by video ID, for marking videos in lists.
    public private(set) var watchProgress: [String: Double] = [:]
    /// The tab on screen, and what is pushed onto each tab's navigation stack.
    public var selectedTab = 0
    public var navigationPaths = Array(repeating: NavigationPath(), count: 4)
    /// The video whose "Add to playlist" sheet is showing.
    public var playlistTarget: Video?
    /// A message for an action that failed away from any screen that could show it.
    public var notice: String?
    /// Newest first.
    public private(set) var recentSearches: [String] {
        didSet { defaults.set(recentSearches, forKey: "search.recent") }
    }
    public var serverSettings: ServerSettings {
        didSet {
            defaults.set(serverSettings.baseURL, forKey: "server.baseURL")
            serverToken.save(serverSettings.token.isEmpty ? nil : serverSettings.token)
        }
    }
    public var backgroundMode: BackgroundMode {
        didSet { defaults.set(backgroundMode.rawValue, forKey: "player.backgroundMode") }
    }

    /// Leave Shorts out of the feed and channel pages.
    public var hideShorts: Bool {
        didSet { defaults.set(hideShorts, forKey: "feed.hideShorts") }
    }

    private static let keychainService = "yt-client"

    public init(googleClientID: String) throws {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let store = try Store(path: folder.appendingPathComponent("yt.sqlite").path)
        let ledger = QuotaLedger(store: store)
        auth = GoogleAuth(clientID: googleClientID, store: KeychainTokenStore(service: Self.keychainService))
        library = Library(store: store, client: YouTubeClient(auth: auth, ledger: ledger), rss: RSSFetcher(store: store), ledger: ledger)
        player = PlayerController(store: store)
        downloads = DownloadManager(store: store, folder: folder.appendingPathComponent("Downloads", isDirectory: true))
        isSignedIn = auth.isSignedIn
        serverSettings = ServerSettings(baseURL: defaults.string(forKey: "server.baseURL") ?? "", token: serverToken.load() ?? "")
        backgroundMode = defaults.string(forKey: "player.backgroundMode").flatMap(BackgroundMode.init(rawValue:)) ?? .audio
        hideShorts = defaults.object(forKey: "feed.hideShorts") as? Bool ?? true
        recentSearches = defaults.stringArray(forKey: "search.recent") ?? []
        reloadWatchProgress()
    }

    /// Nil until a valid address and a token have been entered in Settings.
    public var server: MediaServerClient? {
        let text = serverSettings.baseURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil,
              !serverSettings.token.isEmpty else { return nil }
        return MediaServerClient(baseURL: url, token: serverSettings.token)
    }

    // MARK: Account

    public func makeAuthorizationRequest() -> AuthorizationRequest {
        auth.makeAuthorizationRequest()
    }

    public func completeSignIn(_ request: AuthorizationRequest, callbackURL: URL) async throws {
        try await auth.completeSignIn(request, callbackURL: callbackURL)
        isSignedIn = true
    }

    public func signOut() async {
        closePlayer()
        await auth.signOut()
        isSignedIn = false
    }

    // MARK: Playback

    /// Starts (or returns to) a video and expands the player. A downloaded video plays from the phone's
    /// storage and needs no server.
    public func open(_ video: Video) {
        player.play(video, server: server, localFile: downloads.localFile(for: video.id))
        playerExpanded = true
        reloadWatchProgress()
    }

    /// Stops playback and removes the player from the screen.
    public func closePlayer() {
        player.stop()
        playerExpanded = false
        reloadWatchProgress()
    }

    /// Re-reads how far the videos in the history were watched. Called when playback starts, stops or ends,
    /// and when the history is edited.
    public func reloadWatchProgress() {
        watchProgress = (try? library.store.watchProgress()) ?? [:]
    }

    /// Collapses the player and opens the channel's page on the current tab.
    public func showChannel(_ channel: Channel) {
        playerExpanded = false
        navigationPaths[selectedTab].append(channel)
    }

    /// Marks a video as watched to the end, or as not watched, for the "Watched" marks in lists.
    public func setWatched(_ video: Video, _ watched: Bool) {
        try? library.store.setWatched(video, watched)
        reloadWatchProgress()
    }

    public func retryPlayback() {
        guard let video = player.video else { return }
        player.stop()
        player.play(video, server: server, localFile: downloads.localFile(for: video.id))
    }

    /// Opens a video from the server's list. What is not known locally is taken from the job, so this costs
    /// no API quota; the details screen loads the rest.
    public func open(_ job: ServerJob) {
        let known = try? library.store.videos(ids: [job.videoId]).first
        open(known ?? Video(
            id: job.videoId, channelID: "", channelTitle: job.channelTitle ?? "", title: job.title ?? job.videoId,
            publishedAt: Date(), durationSeconds: job.durationSeconds.map { Int($0) }
        ))
    }

    /// Opens a video known only by its ID, as from a pasted link. Its details come from the local cache
    /// or the API (1 unit); if neither has them, playback starts anyway and the ID stands in for the title.
    public func open(videoID: String) async {
        let known = try? await library.video(id: videoID)
        open(known ?? Video(id: videoID, channelID: "", channelTitle: "", title: videoID, publishedAt: Date()))
    }

    // MARK: Recent searches

    public func rememberSearch(_ query: String) {
        recentSearches = RecentSearches.adding(query, to: recentSearches)
    }

    public func forgetSearch(_ query: String) {
        recentSearches = RecentSearches.removing(query, from: recentSearches)
    }

    public func clearRecentSearches() {
        recentSearches = []
    }

    // MARK: Downloads

    /// Asks the media server to fetch the video into its cache, without playing or saving it to the phone.
    public func saveOnServer(_ video: Video) {
        guard let server else {
            notice = ServerError.notConfigured.errorDescription
            return
        }
        Task {
            do {
                _ = try await server.prepare(videoID: video.id)
            } catch {
                notice = message(for: error)
            }
        }
    }

    public func removeDownload(_ videoID: String) {
        if player.video?.id == videoID, player.isLocal { player.stop() }
        downloads.remove(videoID)
    }

    // MARK: Errors

    /// Text to show for an error. Also notices a dead Google session and sends the user back to sign-in.
    public func message(for error: Error) -> String {
        if let authError = error as? AuthError, authError == .sessionExpired || authError == .notSignedIn {
            isSignedIn = false
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
