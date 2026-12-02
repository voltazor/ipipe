import SwiftUI
import YTCore
#if os(iOS)
import UIKit
#endif

/// Floating button that opens a video by its link. With a YouTube link on the clipboard it opens that at
/// once; otherwise it asks for one.
struct OpenLinkButton: View {
    @Environment(AppModel.self) private var model
    @State private var asking = false
    @State private var input = ""
    @State private var rejected = false
    @State private var opening = false

    var body: some View {
        Button(action: tapped) {
            Group {
                if opening {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "link").font(.title3.weight(.semibold))
                }
            }
            .frame(width: 52, height: 52)
            .background(Color.accentColor, in: Circle())
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .disabled(opening)
        .accessibilityLabel("Open a YouTube link")
        .padding(16)
        .alert("Open video", isPresented: $asking) {
            TextField("YouTube link or video ID", text: $input).literalInput()
            Button("Open") { submit() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(rejected ? "That is not a YouTube video link. Try again." : "Paste or type a YouTube link.")
        }
    }

    private func tapped() {
        if let id = clipboardText().flatMap({ YouTubeLink.videoID(in: $0) }) {
            open(id)
        } else {
            input = ""
            rejected = false
            asking = true
        }
    }

    private func submit() {
        if let id = YouTubeLink.videoID(in: input, allowBareID: true) {
            open(id)
        } else {
            rejected = true
            // Not in the same run-loop turn: the alert is still on its way out.
            Task { asking = true }
        }
    }

    private func open(_ videoID: String) {
        opening = true
        Task {
            await model.open(videoID: videoID)
            opening = false
        }
    }

    private func clipboardText() -> String? {
        #if os(iOS)
        // `hasStrings`/`hasURLs` do not show the system's paste notice; reading does, so only read when there is something.
        let pasteboard = UIPasteboard.general
        guard pasteboard.hasStrings || pasteboard.hasURLs else { return nil }
        return pasteboard.string ?? pasteboard.url?.absoluteString
        #else
        return NSPasteboard.general.string(forType: .string)
        #endif
    }
}
