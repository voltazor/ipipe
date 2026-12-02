import SwiftUI
import YTUI

@main
struct iPipeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            // GOOGLE_CLIENT_ID from Config/Secrets.xcconfig, passed through Info.plist.
            AppRoot(googleClientID: Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String ?? "")
        }
    }
}
