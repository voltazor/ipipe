#if os(iOS)
import UIKit

/// The two things SwiftUI's App type cannot do: restrict rotation at runtime, and take the wake-up call
/// for finished background downloads. The app target installs it with `@UIApplicationDelegateAdaptor`.
public final class AppDelegate: NSObject, UIApplicationDelegate {
    public func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Orientation.allowed
    }

    public func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void
    ) {
        BackgroundTransfers.completionHandler = completionHandler
    }
}

@MainActor
enum Orientation {
    private(set) static var allowed: UIInterfaceOrientationMask = .allButUpsideDown

    /// Restricts the interface to `mask` and, if `target` is given, rotates it there regardless of how
    /// the phone is held.
    static func restrict(to mask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientationMask? = nil, in scene: UIWindowScene?) {
        allowed = mask
        guard let scene else { return }
        // Every controller on screen has to re-read the mask, the presented ones included.
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
        if let target {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
        }
    }
}
#endif
