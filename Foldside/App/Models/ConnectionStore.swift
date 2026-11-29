import Foundation
import Security
import UIKit

/// Persists the connection library as JSON in Application Support, and
/// passwords in the Keychain (device-only, available after first unlock).
@MainActor
final class ConnectionStore: ObservableObject {
    @Published private(set) var connections: [Connection] = []

    private let fileURL: URL
    let supportDirectory: URL
    let thumbnailDirectory: URL

    init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Foldside", isDirectory: true)
        supportDirectory = base
        thumbnailDirectory = base.appendingPathComponent("Thumbnails", isDirectory: true)
        fileURL = base.appendingPathComponent("connections.json")
        try? fm.createDirectory(at: thumbnailDirectory, withIntermediateDirectories: true)
        load()
    }

    var sorted: [Connection] {
        connections.sorted {
            switch ($0.lastConnected, $1.lastConnected) {
            case let (a?, b?): return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }
    }

    func upsert(_ connection: Connection, password: String?, gatewayPassword: String?) {
        if let i = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[i] = connection
        } else {
            connections.append(connection)
        }
        if let password { Keychain.set(password, account: connection.id.uuidString) }
        if let gatewayPassword { Keychain.set(gatewayPassword, account: "gw-" + connection.id.uuidString) }
        save()
    }

    func delete(_ connection: Connection) {
        connections.removeAll { $0.id == connection.id }
        Keychain.delete(account: connection.id.uuidString)
        Keychain.delete(account: "gw-" + connection.id.uuidString)
        try? FileManager.default.removeItem(at: thumbnailURL(for: connection))
        save()
    }

    func duplicate(_ connection: Connection) {
        var copy = connection
        copy.id = UUID()
        copy.name = connection.displayName + " copy"
        copy.lastConnected = nil
        upsert(copy, password: password(for: connection), gatewayPassword: gatewayPassword(for: connection))
    }

    func markConnected(_ id: UUID) {
        guard let i = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[i].lastConnected = Date()
        save()
    }

    func password(for connection: Connection) -> String? {
        Keychain.get(account: connection.id.uuidString)
    }

    func gatewayPassword(for connection: Connection) -> String? {
        Keychain.get(account: "gw-" + connection.id.uuidString)
    }

    // MARK: Thumbnails

    func thumbnailURL(for connection: Connection) -> URL {
        thumbnailDirectory.appendingPathComponent(connection.id.uuidString + ".jpg")
    }

    func thumbnail(for connection: Connection) -> UIImage? {
        UIImage(contentsOfFile: thumbnailURL(for: connection).path)
    }

    func saveThumbnail(_ image: UIImage, for id: UUID) {
        guard let data = image.jpegData(compressionQuality: 0.7) else { return }
        let url = thumbnailDirectory.appendingPathComponent(id.uuidString + ".jpg")
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        objectWillChange.send()
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        connections = (try? JSONDecoder().decode([Connection].self, from: data)) ?? []
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(connections)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            print("Foldside: failed to save connections: \(error)")
        }
    }
}

enum Keychain {
    private static let service = "app.foldside.rdp"

    static func set(_ value: String, account: String) {
        delete(account: account)
        guard !value.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(value.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
