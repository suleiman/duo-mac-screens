import Foundation

/// Client for the Foldside helper on the PC (`pc-helper/foldside_helper.py`), which reports
/// the bounds of the window under a point so the app can zoom to that window.
enum WindowHelper {
    static let port = 48500

    private struct Reply: Decodable {
        struct Window: Decodable {
            let x, y, w, h: Double
        }
        let window: Window?
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// The window under `point` (stream pixels), in stream pixels; `nil` for the desktop or taskbar.
    static func window(at point: CGPoint, streamSize: CGSize, host: String) async throws -> CGRect? {
        var c = URLComponents()
        c.scheme = "http"
        c.host = host
        c.port = port
        c.path = "/window-at"
        c.queryItems = [
            URLQueryItem(name: "sx", value: String(Int(point.x))),
            URLQueryItem(name: "sy", value: String(Int(point.y))),
            URLQueryItem(name: "sw", value: String(Int(streamSize.width))),
            URLQueryItem(name: "sh", value: String(Int(streamSize.height))),
        ]
        guard let url = c.url else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        return reply.window.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
    }
}
