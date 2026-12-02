import SwiftUI

/// The player's own controls, drawn over the video: speed top left, close top right, transport in the
/// middle, the timeline along the bottom with the full-screen toggle in the corner. A tap on the video
/// shows or hides them, and they hide by themselves during playback. A double tap on the left or right
/// half of the video jumps 10 seconds back or forward. In full screen, pinching zooms the video and dragging
/// moves the zoomed video around.
struct PlayerControls: View {
    @Environment(AppModel.self) private var model
    let isFullScreen: Bool
    @Binding var zoom: VideoZoom
    let toggleFullScreen: () -> Void
    let close: () -> Void

    @State private var visible = true
    /// Bumped by every interaction, which restarts the countdown to hiding.
    @State private var interactions = 0
    /// Position under the finger while the timeline is being dragged.
    @State private var scrubPosition: Double?
    /// The jump just made by double tap, shown briefly as feedback. `count` tells repeated jumps apart.
    @State private var jump: (forward: Bool, count: Int)?
    @State private var jumps = 0
    private static let jumpSeconds = 10.0

    private static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    var body: some View {
        let player = model.player
        ZStack {
            GeometryReader { geometry in
                Color.black.opacity(visible ? 0.4 : 0)
                    .ignoresSafeArea(edges: isFullScreen ? .all : [])
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture(count: 2)
                            .onEnded { tap in jumpBy(forward: tap.location.x > geometry.size.width / 2) }
                            .exclusively(before: TapGesture().onEnded {
                                visible.toggle()
                                interactions += 1
                            })
                    )
                    .videoZoomGestures($zoom, videoSize: player.player.currentItem?.presentationSize ?? .zero, enabled: isFullScreen)
            }
            if let jump {
                Label("\(Int(Self.jumpSeconds)) s", systemImage: jump.forward ? "goforward" : "gobackward")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .frame(maxWidth: .infinity, alignment: jump.forward ? .trailing : .leading)
                    .padding(.horizontal, 36)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if player.isBuffering, !visible {
                ProgressView().tint(.white)
            }
            // Kept in the hierarchy while hidden so that an open speed menu is not torn down.
            controls(player)
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)
        }
        .foregroundStyle(.white)
        .animation(.easeInOut(duration: 0.2), value: visible)
        .animation(.easeOut(duration: 0.2), value: jump?.count)
        .task(id: jump?.count) {
            try? await Task.sleep(for: .seconds(0.7))
            if !Task.isCancelled { jump = nil }
        }
        .task(id: interactions) {
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled, player.isPlaying, scrubPosition == nil { visible = false }
        }
    }

    private func jumpBy(forward: Bool) {
        model.player.skip(by: forward ? Self.jumpSeconds : -Self.jumpSeconds)
        jumps += 1
        jump = (forward, jumps)
        interactions += 1
    }

    private func controls(_ player: PlayerController) -> some View {
        ZStack {
            VStack {
                HStack {
                    speedMenu(player)
                    Spacer()
                    button("xmark", label: "Close", action: close)
                }
                Spacer()
                timeline(player)
            }
            HStack(spacing: 40) {
                button("gobackward.10", label: "Back 10 seconds", size: .title2) { player.skip(by: -10) }
                if player.isBuffering {
                    ProgressView().tint(.white).frame(width: 52, height: 52)
                } else {
                    button(player.isPlaying ? "pause.fill" : "play.fill", label: player.isPlaying ? "Pause" : "Play", size: .largeTitle) {
                        player.togglePlayPause()
                    }
                }
                button("goforward.10", label: "Forward 10 seconds", size: .title2) { player.skip(by: 10) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func speedMenu(_ player: PlayerController) -> some View {
        Menu {
            Picker("Playback speed", selection: Binding(get: { player.speed }, set: { player.setSpeed($0); interactions += 1 })) {
                ForEach(Self.speeds, id: \.self) { Text(Self.label($0)).tag($0) }
            }
        } label: {
            Text(Self.label(player.speed))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Playback speed")
    }

    private func timeline(_ player: PlayerController) -> some View {
        let duration = player.durationSeconds ?? 0
        let position = scrubPosition ?? player.currentTime
        return HStack(spacing: 8) {
            Text(Format.duration(Int(position))).font(.caption.monospacedDigit())
            Slider(
                value: Binding(get: { min(position, max(duration, 0)) }, set: { scrubPosition = $0 }),
                in: 0...max(duration, 1)
            ) { editing in
                if !editing, let target = scrubPosition {
                    player.seek(to: target)
                    scrubPosition = nil
                }
                interactions += 1
            }
            .tint(.white)
            .disabled(duration <= 0)
            Text(Format.duration(Int(duration))).font(.caption.monospacedDigit())
            button(
                isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: isFullScreen ? "Exit full screen" : "Full screen", action: toggleFullScreen
            )
        }
    }

    private func button(_ systemImage: String, label: String, size: Font = .headline, action: @escaping () -> Void) -> some View {
        Button {
            action()
            interactions += 1
        } label: {
            Image(systemName: systemImage).font(size).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private static func label(_ speed: Float) -> String {
        "\(speed.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}
