import SwiftUI
import YTCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ServerSettings()
    @State private var health: Result<ServerHealth, Error>?
    @State private var checking = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("https://host.tailnet.ts.net or http://mac.local:8080", text: $draft.baseURL).literalInput()
                SecureField("API token", text: $draft.token)
                Button(checking ? "Checking…" : "Save and test") { Task { await saveAndTest() } }.disabled(checking)
                healthRows
            } header: {
                Text("Media server")
            } footer: {
                Text("The address `tailscale serve` prints on the home server, or its address on your Wi-Fi, and API_TOKEN from its .env file.")
            }

            Section("Playback") {
                Picker("In background", selection: $model.backgroundMode) {
                    ForEach(BackgroundMode.allCases) { Text($0.label).tag($0) }
                }
                NavigationLink("Videos on server") { ServerCacheView() }
                NavigationLink {
                    DownloadsView()
                } label: {
                    LabeledContent("Downloads", value: model.downloads.records.isEmpty ? "None" : Format.bytes(model.downloads.totalBytes))
                }
            }

            Section("Feed") {
                Toggle("Hide Shorts", isOn: $model.hideShorts)
            }

            Section {
                let ledger = model.library.ledger
                ProgressView(value: Double(ledger.usedToday), total: Double(QuotaLedger.dailyLimit)) {
                    Text("\(ledger.usedToday.formatted()) of \(QuotaLedger.dailyLimit.formatted()) units used today")
                }
                LabeledContent("Resets", value: ledger.nextReset.formatted(date: .omitted, time: .shortened))
            } header: {
                Text("YouTube API quota")
            } footer: {
                Text("Counted on this device. Reading costs 1 unit, a like or comment 50, a search 100.")
            }

            Section("Account") {
                Button("Sign out", role: .destructive) { Task { await model.signOut() } }
            }
        }
        .onAppear { draft = model.serverSettings }
        .task {
            if model.server != nil { await test() }
        }
    }

    @ViewBuilder private var healthRows: some View {
        switch health {
        case .success(let health):
            LabeledContent("Status", value: health.status == "ok" ? "OK" : "Degraded")
            LabeledContent("yt-dlp", value: health.ytDlpVersion ?? "missing")
            LabeledContent("PO-token provider", value: health.potProviderOk ? "OK" : "Not responding")
            LabeledContent("Cache", value: "\(Format.bytes(health.cache.usedBytes)) of \(Format.bytes(health.cache.maxBytes))")
        case .failure(let error):
            ErrorBanner(text: model.message(for: error))
        case nil:
            EmptyView()
        }
    }

    private func saveAndTest() async {
        draft.baseURL = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.token = draft.token.trimmingCharacters(in: .whitespacesAndNewlines)
        model.serverSettings = draft
        await test()
    }

    private func test() async {
        guard let server = model.server else {
            health = .failure(ServerError.notConfigured)
            return
        }
        checking = true
        defer { checking = false }
        do {
            health = .success(try await server.health())
        } catch {
            health = .failure(error)
        }
    }
}

/// What the home server has cached. Tap to play, swipe to delete.
private struct ServerCacheView: View {
    @Environment(AppModel.self) private var model
    @State private var list: ServerVideoList?
    @State private var titles: [String: String] = [:]
    @State private var errorText: String?

    var body: some View {
        List {
            if let errorText { ErrorBanner(text: errorText) }
            if let list {
                Section {
                    ForEach(list.videos) { job in
                        Button {
                            model.open(job)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(job.title ?? titles[job.videoId] ?? job.videoId).lineLimit(2)
                                Text(detail(job)).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { list.videos[$0].videoId }
                        Task { await delete(ids) }
                    }
                } footer: {
                    Text("\(Format.bytes(list.usedBytes)) of \(Format.bytes(list.maxBytes)) used. The least recently watched videos are removed automatically when the cache is full.")
                }
            }
        }
        .navigationTitle("Videos on server")
        .inlineTitle()
        .refreshable { await load() }
        .task { await load() }
    }

    private func detail(_ job: ServerJob) -> String {
        var parts = [job.channelTitle, job.state == .ready ? nil : job.state.rawValue.capitalized, Format.bytes(job.sizeBytes)].compactMap { $0 }
        if let height = job.height { parts.append("\(height)p") }
        if let message = job.error?.message { parts.append(message) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let server = model.server else {
            errorText = ServerError.notConfigured.errorDescription
            return
        }
        do {
            let fetched = try await server.videos()
            list = fetched
            // For videos the server has no name for, the local cache may; no API quota is spent on this screen.
            for video in (try? model.library.store.videos(ids: fetched.videos.map(\.videoId))) ?? [] {
                titles[video.id] = video.title
            }
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func delete(_ ids: [String]) async {
        guard let server = model.server else { return }
        for id in ids {
            if model.player.video?.id == id, !model.player.isLocal { model.player.stop() }
            do {
                try await server.delete(videoID: id)
            } catch {
                errorText = model.message(for: error)
            }
        }
        await load()
    }
}
