import SwiftUI
import YTCore

/// The player, sitting above the tabs for as long as a video is loaded. It has two resting states, expanded
/// (video on top, details below) and collapsed (a bar above the tab bar with the video still running in it),
/// and one video view that moves between them, following the finger during a swipe.
struct PlayerOverlay: View {
    @Environment(AppModel.self) private var model
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Full screen asked for with the button. Holding the phone sideways gives full screen as well.
    @State private var fullScreenRequested = false
    /// How far the player is expanded (0...1) while a swipe is in progress.
    @State private var dragExpansion: CGFloat?
    /// Whether the swipe in progress turned out to be a vertical one; nil between swipes.
    @State private var dragIsVertical: Bool?
    /// Full screen only: how far the video is zoomed in and moved, by pinching and dragging.
    @State private var zoom = VideoZoom()

    static let miniHeight: CGFloat = 56
    private static let miniVideoHeight: CGFloat = 40

    private var isFullScreen: Bool {
        model.playerExpanded && dragExpansion == nil && (fullScreenRequested || verticalSizeClass == .compact)
    }

    var body: some View {
        if let video = model.player.video {
            GeometryReader { geometry in
                layout(video, in: geometry)
            }
            .hidingSystemChrome(isFullScreen)
            .animation(.spring(duration: 0.3), value: model.playerExpanded)
            .onChange(of: model.playerExpanded) { _, expanded in
                if !expanded { leaveFullScreen() }
                model.reloadWatchProgress()
            }
            .onChange(of: model.player.finishedCount) {
                if isFullScreen { exitFullScreen() }
                model.reloadWatchProgress()
            }
            .onDisappear { leaveFullScreen() }
            .onChange(of: isFullScreen) { zoom = VideoZoom() }
            .onChange(of: video.id) { zoom = VideoZoom() }
        }
    }

    // MARK: Layout

    private func layout(_ video: Video, in geometry: GeometryProxy) -> some View {
        let size = geometry.size
        let mini = miniBarFrame(in: geometry)
        let expansion = dragExpansion ?? (model.playerExpanded ? 1 : 0)
        let expandedVideo = CGRect(x: 0, y: 0, width: size.width, height: isFullScreen ? size.height : size.width * 9 / 16)
        let miniVideo = CGRect(
            x: mini.minX + 12, y: mini.midY - Self.miniVideoHeight / 2,
            width: Self.miniVideoHeight * 16 / 9, height: Self.miniVideoHeight
        )
        let videoFrame = Self.interpolate(from: miniVideo, to: expandedVideo, by: expansion)
        let swipe = swipeGesture(travel: max(1, miniVideo.minY - expandedVideo.minY))

        return ZStack(alignment: .topLeading) {
            // Covers the tabs when expanded and lets them show through during a swipe.
            (isFullScreen ? Color.black : Color.systemBackground)
                .ignoresSafeArea()
                .opacity(expansion)
                .allowsHitTesting(expansion > 0)

            VideoDetailView(video: video) { model.playerExpanded = false }
                .id(video.id)
                .frame(width: size.width, height: max(0, size.height - expandedVideo.height))
                .offset(y: expandedVideo.height + (1 - expansion) * mini.minY)
                .opacity(isFullScreen ? 0 : expansion)
                .allowsHitTesting(expansion == 1 && !isFullScreen)

            miniBar(video, videoWidth: miniVideo.width)
                .frame(width: mini.width, height: mini.height)
                .offset(x: mini.minX, y: mini.minY)
                .opacity(1 - expansion)
                .allowsHitTesting(expansion == 0)
                .simultaneousGesture(swipe)

            surface(expanded: expansion == 1)
                .frame(width: videoFrame.width, height: videoFrame.height)
                .clipShape(VideoClip(cornerRadius: 6 * (1 - expansion)))
                .offset(x: videoFrame.minX, y: videoFrame.minY)
                .simultaneousGesture(swipe, including: isFullScreen ? .subviews : .all)
        }
    }

    /// Where the collapsed player goes: the placeholder the tabs keep free above the tab bar.
    private func miniBarFrame(in geometry: GeometryProxy) -> CGRect {
        let origin = geometry.frame(in: .global).origin
        let reported = model.miniPlayerFrame
        if reported.width > 0 {
            return reported.offsetBy(dx: -origin.x, dy: -origin.y)
        }
        // Not reported yet (the placeholder appears together with the player): assume a standard tab bar.
        return CGRect(x: 0, y: geometry.size.height - 49 - Self.miniHeight, width: geometry.size.width, height: Self.miniHeight)
    }

    private static func interpolate(from: CGRect, to: CGRect, by fraction: CGFloat) -> CGRect {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * fraction }
        return CGRect(x: mix(from.minX, to.minX), y: mix(from.minY, to.minY), width: mix(from.width, to.width), height: mix(from.height, to.height))
    }

    // MARK: Video surface

    private func surface(expanded: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea(edges: isFullScreen ? .all : [])
            switch model.player.phase {
            case .playing:
                PlayerView(player: model.player.player, backgroundMode: model.backgroundMode)
                    .scaleEffect(zoom.scale)
                    .offset(zoom.offset)
                    .ignoresSafeArea(edges: isFullScreen ? .all : [])
                if expanded {
                    PlayerControls(isFullScreen: isFullScreen, zoom: $zoom, toggleFullScreen: toggleFullScreen) { model.closePlayer() }
                } else {
                    // Keeps touches away from the system player view, so that taps and swipes reach this overlay.
                    Color.clear.contentShape(Rectangle())
                }
            case .failed(let message):
                if expanded {
                    VStack(spacing: 12) {
                        Text(message).multilineTextAlignment(.center)
                        Button("Try again") { model.retryPlayback() }.buttonStyle(.bordered)
                    }
                    .foregroundStyle(.white).padding(.horizontal, 32).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .preparing, .idle:
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    if expanded { Text(preparingText).font(.footnote) }
                }
                .foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if expanded, model.player.phase != .playing { // While playing, the player's own controls have this button.
                Button { model.closePlayer() } label: {
                    Image(systemName: "xmark").font(.headline).frame(minWidth: 44, minHeight: 44)
                }
                .foregroundStyle(.white).padding(.horizontal, 8).padding(.vertical, 6)
                .accessibilityLabel("Close")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !model.playerExpanded { model.playerExpanded = true }
        }
    }

    private var preparingText: String {
        switch model.player.job?.state {
        case .queued: "Waiting for a free download slot…"
        case .downloading: "Server is fetching the video…"
        default: "Contacting media server…"
        }
    }

    // MARK: Collapsed bar

    /// Title and buttons of the collapsed player. The video itself is drawn over the space left free at the start.
    private func miniBar(_ video: Video, videoWidth: CGFloat) -> some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: videoWidth)
            VStack(alignment: .leading) {
                Text(video.title).font(.footnote.weight(.medium)).lineLimit(1)
                Text(video.channelTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if model.player.phase == .playing {
                Button { model.player.togglePlayPause() } label: {
                    Image(systemName: model.player.isPlaying ? "pause.fill" : "play.fill").frame(width: 36, height: 44)
                }
                .accessibilityLabel(model.player.isPlaying ? "Pause" : "Play")
            }
            Button { model.closePlayer() } label: {
                Image(systemName: "xmark").frame(width: 36, height: 44)
            }
            .accessibilityLabel("Close")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.bar)
        .contentShape(Rectangle())
        .onTapGesture { model.playerExpanded = true }
    }

    // MARK: Swipe

    /// Swiping the video down collapses the player, swiping the collapsed player up expands it. `travel` is
    /// the distance the video covers between the two states.
    private func swipeGesture(travel: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                if dragIsVertical == nil {
                    // Sideways drags belong to the timeline.
                    dragIsVertical = abs(value.translation.height) > abs(value.translation.width)
                }
                guard dragIsVertical == true else { return }
                let start: CGFloat = model.playerExpanded ? 1 : 0
                dragExpansion = min(1, max(0, start - value.translation.height / travel))
            }
            .onEnded { value in
                defer { dragIsVertical = nil }
                guard dragIsVertical == true, let reached = dragExpansion else {
                    dragExpansion = nil
                    return
                }
                let start: CGFloat = model.playerExpanded ? 1 : 0
                let projected = start - value.predictedEndTranslation.height / travel
                // A quarter of the way, or a flick that would carry it past half, is enough to switch state.
                let expand = model.playerExpanded ? reached > 0.75 && projected > 0.5 : reached > 0.25 || projected > 0.5
                withAnimation(.spring(duration: 0.3)) {
                    dragExpansion = nil
                    model.playerExpanded = expand
                }
            }
    }

    // MARK: Full screen

    private func toggleFullScreen() {
        if isFullScreen {
            exitFullScreen()
        } else {
            fullScreenRequested = true
            // A vertical video fills the screen best with the phone upright.
            let size = model.player.player.currentItem?.presentationSize ?? .zero
            if size.width >= size.height { rotate(toLandscape: true) }
        }
    }

    /// Back to the expanded player with the phone upright, whether full screen came from the button or
    /// from holding the phone sideways.
    private func exitFullScreen() {
        fullScreenRequested = false
        rotate(toLandscape: false)
    }

    /// Called when the player is collapsed or closed. Turns the interface back only if the app turned it.
    private func leaveFullScreen() {
        fullScreenRequested = false
        #if os(iOS)
        if Orientation.allowed != .allButUpsideDown { rotate(toLandscape: false) }
        #endif
    }

    /// Turns the interface without the phone being turned, and back.
    private func rotate(toLandscape: Bool) {
        #if os(iOS)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        if toLandscape {
            Orientation.restrict(to: .landscape, rotateTo: .landscapeRight, in: scene)
        } else {
            Orientation.restrict(to: .allButUpsideDown, rotateTo: .portrait, in: scene)
        }
        #endif
    }
}

/// Keeps room for the collapsed player at the bottom of a tab and tells the overlay where that room is.
struct MiniPlayerPlaceholder: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.player.video != nil {
            Color.clear
                .frame(height: PlayerOverlay.miniHeight)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if frame.width > 0 { model.miniPlayerFrame = frame }
                }
        }
    }
}

/// Rounds the corners of the collapsed video. Fully expanded it does not clip at all, so that a full-screen
/// video can reach past the safe area, under the home indicator.
private struct VideoClip: Shape {
    var cornerRadius: CGFloat

    var animatableData: CGFloat {
        get { cornerRadius }
        set { cornerRadius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        cornerRadius > 0 ? Path(roundedRect: rect, cornerRadius: cornerRadius) : Path(rect.insetBy(dx: -1000, dy: -1000))
    }
}

private extension Color {
    static var systemBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}
