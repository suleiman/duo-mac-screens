import Foundation

/// Files sent from the PC with Explorer's "Send to > Foldside (iPhone)". The Foldside helper
/// on the PC keeps them in an outbox; the phone downloads each into its Documents folder,
/// which the Files app shows under On My iPhone > Foldside, then tells the helper to drop it.
enum FileInbox {
    struct Item: Decodable, Identifiable {
        let id: String
        let name: String
        let size: Int64
    }

    private struct Listing: Decodable { let files: [Item] }

    private static let quick: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let transfer: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 4 * 3600
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static func url(_ host: String, _ path: String) throws -> URL {
        var c = URLComponents()
        c.scheme = "http"
        c.host = host
        c.port = WindowHelper.port
        c.path = path
        guard let url = c.url else { throw URLError(.badURL) }
        return url
    }

    /// What the PC has waiting. Throws when the helper can't be reached.
    static func pending(host: String) async throws -> [Item] {
        let (data, response) = try await quick.data(from: url(host, "/files"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Listing.self, from: data).files
    }

    /// Downloads one file into Documents (renamed if the name is taken), then removes it from
    /// the PC's outbox. Returns the saved file.
    static func receive(_ item: Item, host: String) async throws -> URL {
        let (temp, response) = try await transfer.download(from: url(host, "/files/" + item.id))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: temp)
            throw URLError(.badServerResponse)
        }
        let dest = uniqueDestination(for: item.name)
        try FileManager.default.moveItem(at: temp, to: dest)
        var delete = URLRequest(url: try url(host, "/files/" + item.id))
        delete.httpMethod = "DELETE"
        _ = try? await quick.data(for: delete)
        return dest
    }

    private static func uniqueDestination(for name: String) -> URL {
        // Keep only the last path component: the name comes from the PC.
        let clean = (name as NSString).lastPathComponent.trimmingCharacters(in: .whitespaces)
        let safe = clean.isEmpty || clean.hasPrefix(".") ? "File" + clean : clean
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension
        var candidate = folder.appendingPathComponent(safe)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = folder.appendingPathComponent(numbered)
            n += 1
        }
        return candidate
    }
}
