import Foundation
import Security
import UIKit

/// Persists the connection library as JSON in Application Support, and each PC's
/// pinned Sunshine certificate in the Keychain (device-only, available after first unlock).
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

    func upsert(_ connection: Connection) {
        if let i = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[i] = connection
        } else {
            connections.append(connection)
        }
        save()
    }

    func delete(_ connection: Connection) {
        connections.removeAll { $0.id == connection.id }
        clearServerCertificate(for: connection.id)
        // Remove what the RDP-era app kept for this entry.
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
        upsert(copy)
        if let cert = serverCertificate(for: connection.id) { setServerCertificate(cert, for: copy.id) }
    }

    func markConnected(_ id: UUID) {
        guard let i = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[i].lastConnected = Date()
        save()
    }

    // MARK: Pairing

    /// The PC's certificate (PEM) saved when this phone was paired with it.
    func serverCertificate(for id: UUID) -> Data? {
        Keychain.getData(account: "server-" + id.uuidString)
    }

    func setServerCertificate(_ pem: Data, for id: UUID) {
        Keychain.setData(pem, account: "server-" + id.uuidString)
        objectWillChange.send()
    }

    func clearServerCertificate(for id: UUID) {
        Keychain.delete(account: "server-" + id.uuidString)
        ClientIdentity.forget(for: id)
        objectWillChange.send()
    }

    func isPaired(_ id: UUID) -> Bool { serverCertificate(for: id) != nil }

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

    static func setData(_ value: Data, account: String) {
        delete(account: account)
        guard !value.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: value,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func getData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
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
