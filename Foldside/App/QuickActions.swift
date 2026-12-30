import UIKit

/// The Home Screen quick actions: long-press the Foldside icon for **Connect to <name>**, one for
/// each of the most recently used computers. Tapping one launches straight into that session,
/// the same way a `foldside://connect` link or the Connect to Computer Shortcut does.
@MainActor
enum QuickActions {
    static let connectType = "com.foldside.app.connect"
    /// iOS shows up to four quick actions for an app.
    static let limit = 4

    /// The computers to offer: most recently connected first, then the ones never connected to,
    /// in the order they were added.
    static func recent(_ connections: [Connection]) -> [Connection] {
        let ordered = connections.enumerated().sorted { a, b in
            switch (a.element.lastConnected, b.element.lastConnected) {
            case let (x?, y?): return x != y ? x > y : a.offset < b.offset
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.offset < b.offset
            }
        }
        return ordered.prefix(limit).map { $0.element }
    }

    /// Rebuilds the list. Called whenever the library changes or a computer is connected to.
    static func refresh(from store: ConnectionStore) {
        UIApplication.shared.shortcutItems = recent(store.connections).map { c in
            UIApplicationShortcutItem(type: connectType,
                                      localizedTitle: "Connect to \(c.displayName)",
                                      localizedSubtitle: c.host,
                                      icon: UIApplicationShortcutIcon(systemImageName: "display"),
                                      userInfo: ["id": c.id.uuidString as NSString])
        }
    }

    /// Opens the session a quick action asks for. `LibraryView` watches `pendingConnect`, as it
    /// does for a deep link. An item for a computer that has since been deleted does nothing.
    @discardableResult
    static func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type == connectType,
              let raw = item.userInfo?["id"] as? String, let id = UUID(uuidString: raw),
              let match = ConnectionStore.shared.connection(id: id) else { return false }
        ConnectionStore.shared.pendingConnect = match
        return true
    }
}
