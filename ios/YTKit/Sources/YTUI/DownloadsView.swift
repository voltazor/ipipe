import SwiftUI
import YTCore

/// Videos saved on the phone. They play without the media server.
struct DownloadsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let downloads = model.downloads
        List {
            Section {
                ForEach(downloads.records) { record in
                    Button {
                        if record.completed { model.open(record.video) }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            VideoRow(video: record.video)
                            status(record, progress: downloads.active[record.id])
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    offsets.map { downloads.records[$0].id }.forEach(model.removeDownload)
                }
            } footer: {
                if !downloads.records.isEmpty {
                    Text("\(Format.bytes(downloads.totalBytes)) on this iPhone. Swipe to remove.")
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Downloads")
        .inlineTitle()
        .overlay {
            if downloads.records.isEmpty {
                ContentUnavailableView(
                    "No downloads", systemImage: "arrow.down.circle",
                    description: Text("Open a video and tap Download to keep it on this iPhone.")
                )
            }
        }
    }

    @ViewBuilder private func status(_ record: DownloadRecord, progress: DownloadManager.Progress?) -> some View {
        switch progress {
        case .onServer(let fraction):
            ProgressView(value: fraction) { Text("Waiting for the server…").font(.caption) }
        case .transferring(let fraction):
            ProgressView(value: fraction) { Text("Downloading \(Int(fraction * 100))%").font(.caption) }
        case .failed(let message):
            ErrorBanner(text: message)
        case nil:
            if record.completed {
                Text(Format.bytes(record.sizeBytes)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
