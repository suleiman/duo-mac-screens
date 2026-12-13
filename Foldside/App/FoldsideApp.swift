import SwiftUI

@main
struct FoldsideApp: App {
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
