import SwiftUI
import UIKit

@main
struct FoldsideApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = ConnectionStore.shared

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(store)
                .tint(Color("AccentColor"))
                .onOpenURL { url in
                    // foldside://connect?host=… (or ?id=… / /<id>): jump straight into a session.
                    if let c = store.connection(for: url) { store.pendingConnect = c }
                }
        }
    }
}

/// Only here to hand the window scene a delegate that hears about Home Screen quick actions.
/// SwiftUI still creates the window and delivers `onOpenURL`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

/// Receives the quick action picked from the app icon's long-press menu (see `QuickActions`).
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    /// The app was launched by the quick action.
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem { QuickActions.handle(item) }
    }

    /// The app was already running.
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(QuickActions.handle(shortcutItem))
    }
}
