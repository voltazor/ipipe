import SwiftUI

/// Zoom and pan of the full-screen video, as in Photos: `scale` is applied around the centre of the screen,
/// then the video is moved by `offset`.
struct VideoZoom: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    static let maxScale: CGFloat = 5

    var isZoomed: Bool { scale > 1.001 }

    /// How far the video may be moved each way before an edge of it comes inside the screen.
    func maxOffset(video: CGSize, in container: CGSize) -> CGSize {
        CGSize(width: max(0, (video.width * scale - container.width) / 2), height: max(0, (video.height * scale - container.height) / 2))
    }

    /// The resting state after a gesture: scale within bounds and no empty space showing where the video could cover it.
    func settled(video: CGSize, in container: CGSize) -> VideoZoom {
        let scale = min(Self.maxScale, max(1, scale))
        guard scale > 1.001 else { return VideoZoom() }
        var result = VideoZoom(scale: scale, offset: offset * (scale / self.scale))
        let limit = result.maxOffset(video: video, in: container)
        result.offset = CGSize(width: min(limit.width, max(-limit.width, result.offset.width)), height: min(limit.height, max(-limit.height, result.offset.height)))
        return result
    }
}

private func * (size: CGSize, factor: CGFloat) -> CGSize {
    CGSize(width: size.width * factor, height: size.height * factor)
}

extension View {
    /// Pinch to zoom the video and drag to move it while zoomed. Attach it to a view covering the video, centred on it.
    /// `videoSize` is the video's own size, used to find where its picture ends.
    func videoZoomGestures(_ zoom: Binding<VideoZoom>, videoSize: CGSize, enabled: Bool) -> some View {
        modifier(VideoZoomGestures(zoom: zoom, videoSize: videoSize, enabled: enabled))
    }
}

private struct VideoZoomGestures: ViewModifier {
    @Binding var zoom: VideoZoom
    let videoSize: CGSize
    let enabled: Bool

    @State private var containerSize: CGSize = .zero
    /// Zoom at the start of the pinch in progress, and the point between the fingers relative to the centre.
    @State private var pinchStart: (zoom: VideoZoom, anchor: CGPoint)?
    /// Drag translation already applied, so each update moves the video by the change since the last one.
    @State private var appliedTranslation: CGSize?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
            .simultaneousGesture(pinch.simultaneously(with: pan), including: enabled ? .all : .subviews)
    }

    /// The picture as fitted to the screen at scale 1.
    private var fittedVideo: CGSize {
        guard videoSize.width > 0, videoSize.height > 0 else { return containerSize }
        let factor = min(containerSize.width / videoSize.width, containerSize.height / videoSize.height)
        return CGSize(width: videoSize.width * factor, height: videoSize.height * factor)
    }

    private var pinch: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0)
            .onChanged { value in
                if pinchStart == nil {
                    let anchor = CGPoint(x: value.startLocation.x - containerSize.width / 2, y: value.startLocation.y - containerSize.height / 2)
                    pinchStart = (zoom, anchor)
                }
                guard let (start, anchor) = pinchStart else { return }
                let scale = Self.resisted(start.scale * value.magnification)
                // Keep the point that was between the fingers where it was.
                let ratio = scale / start.scale
                zoom = VideoZoom(scale: scale, offset: CGSize(
                    width: anchor.x - (anchor.x - start.offset.width) * ratio,
                    height: anchor.y - (anchor.y - start.offset.height) * ratio
                ))
            }
            .onEnded { _ in
                pinchStart = nil
                settle()
            }
    }

    private var pan: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                let applied = appliedTranslation ?? .zero
                appliedTranslation = value.translation
                guard pinchStart == nil, zoom.isZoomed else { return }
                let limit = zoom.maxOffset(video: fittedVideo, in: containerSize)
                zoom.offset.width += Self.step(value.translation.width - applied.width, from: zoom.offset.width, limit: limit.width)
                zoom.offset.height += Self.step(value.translation.height - applied.height, from: zoom.offset.height, limit: limit.height)
            }
            .onEnded { value in
                appliedTranslation = nil
                guard pinchStart == nil, zoom.isZoomed else { return }
                // Carry on in the direction of a flick, then stop at the edges.
                zoom.offset.width += (value.predictedEndTranslation.width - value.translation.width) * 0.5
                zoom.offset.height += (value.predictedEndTranslation.height - value.translation.height) * 0.5
                settle(duration: 0.5)
            }
    }

    private func settle(duration: Double = 0.3) {
        let settled = zoom.settled(video: fittedVideo, in: containerSize)
        withAnimation(.spring(duration: duration, bounce: 0)) { zoom = settled }
    }

    /// Past the edge the video moves only a third as far as the finger.
    private static func step(_ delta: CGFloat, from offset: CGFloat, limit: CGFloat) -> CGFloat {
        abs(offset + delta) > limit && abs(offset + delta) > abs(offset) ? delta / 3 : delta
    }

    /// Beyond the scale limits the pinch has less and less effect; the video springs back when let go.
    private static func resisted(_ scale: CGFloat) -> CGFloat {
        if scale < 1 { return 1 - (1 - scale) / 2 }
        if scale > VideoZoom.maxScale { return VideoZoom.maxScale + (scale - VideoZoom.maxScale) / 4 }
        return scale
    }
}
