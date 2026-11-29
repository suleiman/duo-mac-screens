import Foundation

/// A saved Remote Desktop target. Passwords live in the Keychain, never here.
struct Connection: Identifiable, Codable, Hashable {
    enum Resolution: Codable, Hashable {
        /// Follow the size of the view (and re-fit when the phone folds/unfolds).
        case matchScreen
        case fixed(width: Int, height: Int)
    }

    /// How many remote pixels per iOS point when matching the screen.
    enum Sharpness: String, Codable, CaseIterable, Identifiable {
        case fast      // 1× — least bandwidth
        case balanced  // 2×
        case retina    // native (3× on iPhone)
        var id: String { rawValue }
        var label: String {
            switch self {
            case .fast: "Fast"
            case .balanced: "Balanced"
            case .retina: "Retina"
            }
        }
    }

    enum Quality: String, Codable, CaseIterable, Identifiable {
        case best, lowBandwidth
        var id: String { rawValue }
        var label: String { self == .best ? "Best quality" : "Save bandwidth" }
    }

    var id = UUID()
    var name: String = ""
    var host: String = ""
    var port: Int = 3389
    var username: String = ""
    var domain: String = ""

    var resolution: Resolution = .matchScreen
    var sharpness: Sharpness = .balanced
    /// Windows UI size relative to iOS UI, in percent (100 = same physical size as iOS text).
    var textSize: Int = 100
    var quality: Quality = .best
    /// nil = default (on). Optional so libraries saved before this field existed still decode.
    var h264: Bool?
    var useH264: Bool {
        get { h264 ?? true }
        set { h264 = newValue }
    }
    var adminSession = false
    var defaultInputMode: InputMode = .touch

    var gatewayHost: String = ""
    var gatewayPort: Int = 443
    var gatewayUsername: String = ""

    var tint: Tint = .teal
    var lastConnected: Date?

    var displayName: String { name.isEmpty ? host : name }

    /// Accepts "pc.local", "10.0.0.5:3390", "[fe80::1]:3389".
    var endpoint: (host: String, port: Int) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let h = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()) { return (h, p) }
            return (h, port)
        }
        let parts = trimmed.split(separator: ":")
        if parts.count == 2, let p = Int(parts[1]) { return (String(parts[0]), p) }
        return (trimmed, port)
    }

    enum Tint: String, Codable, CaseIterable, Identifiable {
        case teal, indigo, orange, pink, green, slate
        var id: String { rawValue }
    }
}

enum InputMode: String, Codable, CaseIterable, Identifiable {
    /// Finger is the mouse: tap where you want to click.
    case touch
    /// Screen is a laptop trackpad driving an on-screen cursor.
    case trackpad
    var id: String { rawValue }
    var label: String { self == .touch ? "Touch" : "Trackpad" }
    var symbol: String { self == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left" }
}
