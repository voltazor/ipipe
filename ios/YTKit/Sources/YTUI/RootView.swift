import AuthenticationServices
import SwiftUI
import YTCore

/// The whole app. The Xcode target only has to put this in a WindowGroup.
public struct AppRoot: View {
    @State private var model: AppModel?
    @State private var startupError: String?
    private let googleClientID: String

    public init(googleClientID: String) {
        self.googleClientID = googleClientID
    }

    public var body: some View {
        Group {
            if let model {
                RootView().environment(model)
            } else if let startupError {
                ContentUnavailableView("Cannot start", systemImage: "exclamationmark.triangle", description: Text(startupError))
            } else {
                ProgressView()
            }
        }
        .task {
            guard model == nil else { return }
            guard googleClientID.hasSuffix(".apps.googleusercontent.com") else {
                startupError = "GOOGLE_CLIENT_ID is missing. Set it in ios/Config/Secrets.xcconfig and rebuild."
                return
            }
            do {
                model = try AppModel(googleClientID: googleClientID)
            } catch {
                startupError = error.localizedDescription
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            if model.isSignedIn {
                MainTabs()
                PlayerOverlay()
            } else {
                SignInView()
            }
        }
        .sheet(item: Binding(get: { model.playlistTarget }, set: { model.playlistTarget = $0 })) { video in
            AddToPlaylistSheet(video: video)
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } }),
            presenting: model.notice
        ) { _ in
            Button("OK") {}
        } message: { text in
            Text(text)
        }
    }
}

private struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var errorText: String?
    @State private var working = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "play.rectangle.fill").font(.system(size: 64)).foregroundStyle(.red)
            Text("Sign in to load your subscriptions").font(.headline)
            Button("Sign in with Google") {
                Task { await signIn() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(working)
            if let errorText { ErrorBanner(text: errorText) }
        }
        .padding()
    }

    private func signIn() async {
        working = true
        defer { working = false }
        let request = model.makeAuthorizationRequest()
        do {
            let callback = try await webAuthenticationSession.authenticate(using: request.url, callbackURLScheme: request.callbackScheme)
            try await model.completeSignIn(request, callbackURL: callback)
            errorText = nil
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            errorText = nil
        } catch {
            errorText = model.message(for: error)
        }
    }
}

private struct MainTabs: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            tab(0, "Feed", systemImage: "house") { FeedView() }
            tab(1, "Subscriptions", systemImage: "person.2") { SubscriptionsView() }
            tab(2, "Playlists", systemImage: "list.bullet.rectangle") { PlaylistsView() }
            tab(3, "Settings", systemImage: "gearshape") { SettingsView() }
        }
    }

    private func tab(_ index: Int, _ title: String, systemImage: String, @ViewBuilder content: () -> some View) -> some View {
        @Bindable var model = model
        return NavigationStack(path: $model.navigationPaths[index]) {
            content()
                .navigationTitle(title)
                .navigationDestination(for: Channel.self) { ChannelView(channel: $0) }
        }
        // On the stack, not its root view, so screens pushed onto it leave room for the collapsed player too.
        .safeAreaInset(edge: .bottom, spacing: 0) { MiniPlayerPlaceholder() }
        .tabItem { Label(title, systemImage: systemImage) }
        .tag(index)
    }
}
