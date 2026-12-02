import SwiftUI
import YTCore

/// Videos played in this app, most recent first. Kept on this iPhone only; YouTube's own watch history
/// cannot be read or written through the Data API.
struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [HistoryEntry] = []
    @State private var confirmingClear = false

    var body: some View {
        List {
            ForEach(entries) { entry in
                Button {
                    model.open(entry.video)
                } label: {
                    VideoRow(video: entry.video, progress: entry.progress, watchedAt: entry.watchedAt)
                }
                .buttonStyle(.plain)
                .videoActions(entry.video)
            }
            .onDelete { offsets in
                for id in offsets.map({ entries[$0].id }) { try? model.library.store.removeFromHistory(videoID: id) }
                reload()
                model.reloadWatchProgress()
            }
        }
        .listStyle(.plain)
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("Nothing watched yet", systemImage: "clock.arrow.circlepath", description: Text("Videos you play appear here."))
            }
        }
        .toolbar {
            if !entries.isEmpty {
                Button("Clear") { confirmingClear = true }
            }
        }
        .confirmationDialog("Clear the watch history on this iPhone?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) {
                try? model.library.store.clearHistory()
                reload()
                model.reloadWatchProgress()
            }
        }
        .onAppear(perform: reload)
        // A video that starts, or is closed after being watched for a while, changes the list.
        .onChange(of: model.player.video?.id) { reload() }
        .onChange(of: model.playerExpanded) { reload() }
        // Marked watched or unwatched from a long-press menu.
        .onChange(of: model.watchProgress) { reload() }
    }

    private func reload() {
        entries = (try? model.library.store.history()) ?? []
    }
}
