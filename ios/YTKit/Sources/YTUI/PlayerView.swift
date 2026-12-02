import AVKit
import SwiftUI

/// The bare video surface. The controls are drawn on top of it by `PlayerControls`.
struct PlayerView: View {
    let player: AVPlayer
    let backgroundMode: BackgroundMode

    var body: some View {
        SystemPlayer(player: player, backgroundMode: backgroundMode)
    }
}

#if os(iOS)
import UIKit

/// AVPlayerViewController with its own controls switched off. It is used rather than a plain player
/// layer because it brings Picture in Picture along.
private struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let backgroundMode: BackgroundMode

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = false
        controller.allowsPictureInPicturePlayback = true
        controller.updatesNowPlayingInfoCenter = false // PlayerController owns the lock-screen info.
        controller.allowsVideoFrameAnalysis = false // No Live Text ("Select Text") button over a paused frame.
        controller.delegate = context.coordinator
        context.coordinator.attach(to: controller)
        apply(backgroundMode, to: controller, coordinator: context.coordinator)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        apply(backgroundMode, to: controller, coordinator: context.coordinator)
    }

    private func apply(_ mode: BackgroundMode, to controller: AVPlayerViewController, coordinator: Coordinator) {
        controller.canStartPictureInPictureAutomaticallyFromInline = mode == .pictureInPicture
        coordinator.detachInBackground = mode == .audio
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        private let player: AVPlayer
        private weak var controller: AVPlayerViewController?
        private var pictureInPictureActive = false
        private var observers: [NSObjectProtocol] = []
        var detachInBackground = true

        init(player: AVPlayer) {
            self.player = player
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        /// iOS pauses a player that is attached to a view when the app goes to the background.
        /// Detaching it while backgrounded keeps the audio going; it is reattached on return.
        func attach(to controller: AVPlayerViewController) {
            self.controller = controller
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.detachInBackground, !self.pictureInPictureActive else { return }
                self.controller?.player = nil
            })
            observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.controller?.player = self.player
            })
        }

        func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            pictureInPictureActive = true
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            pictureInPictureActive = false
        }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            completionHandler(true)
        }
    }
}
#else
import AppKit

private struct SystemPlayer: NSViewRepresentable {
    let player: AVPlayer
    let backgroundMode: BackgroundMode

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}
#endif
