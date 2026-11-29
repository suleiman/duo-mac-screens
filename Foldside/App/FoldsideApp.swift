import SwiftUI

@main
struct FoldsideApp: App {
    @StateObject private var store = ConnectionStore()

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(store)
                .tint(Color("AccentColor"))
        }
    }
}
