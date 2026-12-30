import Foundation

/// A saved PC running Sunshine. The pairing certificate lives in the Keychain, not here.
struct Connection: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String = ""
    /// Tailscale name, IP address or LAN name; may end in ":port" for Sunshine's HTTP port.
    var host: String = ""
    var port: Int = 47989

    /// Stream size. Sunshine scales the PC's screen to this; it never changes the PC's resolution.
    var width: Int = 1920
    var height: Int = 1080
    var fps: Int = 60
    /// 0 = pick from resolution and frame rate.
    var bitrateKbps: Int = 0
    var preferHEVC = true
    /// Where the PC's sound plays.
    var sound: SoundOutput = .phone
    /// The Sunshine application to start or rejoin. "Desktop" mirrors the console session.
    var appName: String = "Desktop"

    var defaultInputMode: InputMode = .touch
    var tint: Tint = .teal
    var lastConnected: Date?
    /// The PC's MAC address (e.g. "AA:BB:CC:DD:EE:FF"), for Wake-on-LAN. Empty = no wake.
    var macAddress: String = ""

    /// Which remote-desktop protocol this host speaks. Existing hosts load as Moonlight.
    var backend: RemoteBackend = .moonlight
    /// TCP port for Apple Screen Sharing (VNC/RFB). Only used when `backend == .screenSharing`.
    var screenSharingPort: Int = 5900

    init() {}

    var displayName: String { name.isEmpty ? host : name }

    /// Sunshine keeps the PC's speakers on unless sound plays only on the phone.
    var playAudioOnPC: Bool { sound != .phone }
    var playAudioOnPhone: Bool { sound != .pc }

    var streamMode: (width: Int, height: Int, fps: Int) {
        (max(640, width - width % 2), max(360, height - height % 2), [30, 60, 90, 120].contains(fps) ? fps : 60)
    }

    /// Moonlight's defaults: ~20 Mbps for 1080p60, scaled by pixels and frame rate.
    static func autoBitrate(width: Int, height: Int, fps: Int) -> Int {
        let pixels = Double(width * height) / (1920 * 1080)
        let kbps = 20000 * pixels * Double(fps) / 60
        return min(150_000, max(4000, Int(kbps / 500) * 500))
    }

    var effectiveBitrateKbps: Int {
        bitrateKbps > 0 ? bitrateKbps : Self.autoBitrate(width: streamMode.width, height: streamMode.height, fps: streamMode.fps)
    }

    /// Accepts "pc.tailnet.ts.net", "100.84.85.86", "10.0.0.5:47989", "[fd7a::1]:47989".
    var endpoint: (host: String, port: Int) { parsedEndpoint(defaultPort: port) }

    /// The host and TCP port for Apple Screen Sharing. An explicit ":port" in `host` still wins,
    /// otherwise the Screen Sharing port (5900 by default) is used instead of the Sunshine one.
    var screenSharingEndpoint: (host: String, port: Int) { parsedEndpoint(defaultPort: screenSharingPort) }

    private func parsedEndpoint(defaultPort: Int) -> (host: String, port: Int) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let h = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()) { return (h, p) }
            return (h, defaultPort)
        }
        let parts = trimmed.split(separator: ":")
        if parts.count == 2, let p = Int(parts[1]) { return (String(parts[0]), p) }
        return (trimmed, defaultPort)
    }

    /// A deep link that opens Foldside and connects to this PC. Resolved by
    /// `ConnectionStore.connection(for:)`; also what the "Connect to <name>" Shortcut drives.
    var connectURL: URL {
        var comps = URLComponents()
        comps.scheme = "foldside"
        comps.host = "connect"
        comps.queryItems = [URLQueryItem(name: "host", value: host)]
        return comps.url ?? URL(string: "foldside://connect")!
    }

    /// Sunshine's web UI, where the pairing PIN is entered.
    var webUIURL: String {
        let h = endpoint.host
        return "https://\(h.contains(":") ? "[\(h)]" : h):\(endpoint.port + 1)"
    }

    enum Tint: String, Codable, CaseIterable, Identifiable {
        case teal, indigo, orange, pink, green, slate
        var id: String { rawValue }
    }

    // Every field is optional on disk so older libraries (and the RDP-era format) still load.
    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, width, height, fps, bitrateKbps, preferHEVC, sound, appName
        case defaultInputMode, tint, lastConnected, macAddress, backend, screenSharingPort
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        let savedPort = try c.decodeIfPresent(Int.self, forKey: .port) ?? 47989
        port = savedPort == 3389 ? 47989 : savedPort // RDP-era entries
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 1920
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 1080
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        bitrateKbps = try c.decodeIfPresent(Int.self, forKey: .bitrateKbps) ?? 0
        preferHEVC = try c.decodeIfPresent(Bool.self, forKey: .preferHEVC) ?? true
        sound = (try? c.decodeIfPresent(SoundOutput.self, forKey: .sound)) ?? .phone
        appName = try c.decodeIfPresent(String.self, forKey: .appName) ?? "Desktop"
        defaultInputMode = (try? c.decodeIfPresent(InputMode.self, forKey: .defaultInputMode)) ?? .touch
        tint = (try? c.decodeIfPresent(Tint.self, forKey: .tint)) ?? .teal
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? ""
        // Hosts saved before Screen Sharing existed have no backend field and stay on Moonlight,
        // keeping their Sunshine pairing untouched.
        backend = (try? c.decodeIfPresent(RemoteBackend.self, forKey: .backend)) ?? .moonlight
        screenSharingPort = try c.decodeIfPresent(Int.self, forKey: .screenSharingPort) ?? 5900
    }
}

enum SoundOutput: String, Codable, CaseIterable, Identifiable {
    case phone, pc, both
    var id: String { rawValue }
    var label: String {
        switch self {
        case .phone: "This phone"
        case .pc: "The PC"
        case .both: "Both"
        }
    }
}

enum InputMode: String, Codable, CaseIterable, Identifiable {
    /// Finger is the mouse: tap where you want to click.
    case touch
    /// Screen is a laptop trackpad driving the PC's pointer.
    case trackpad
    /// Fingers are sent to the PC as real touch contacts, as if the phone were its touchscreen.
    /// Only where the host accepts them (Sunshine on Windows); see `available(directTouch:)`.
    case direct
    var id: String { rawValue }
    var label: String {
        switch self {
        case .touch: "Touch"
        case .trackpad: "Trackpad"
        case .direct: "Direct touch"
        }
    }
    var symbol: String {
        switch self {
        case .touch: "hand.point.up.left"
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .direct: "hand.draw"
        }
    }

    /// The modes to offer: Direct touch only where the host takes real touch input.
    static func available(directTouch: Bool) -> [InputMode] {
        allCases.filter { $0 != .direct || directTouch }
    }

    /// This mode, or Touch when it is Direct touch and the host can't take it.
    func resolved(directTouch: Bool) -> InputMode {
        self == .direct && !directTouch ? .touch : self
    }

    /// The mode after this one among `modes` (the dock's input button cycles through them).
    func next(in modes: [InputMode]) -> InputMode {
        guard let i = modes.firstIndex(of: self) else { return modes.first ?? .touch }
        return modes[(i + 1) % modes.count]
    }
}

extension Connection {
    private static func directTouchKey(_ id: UUID) -> String { "directTouch.host." + id.uuidString }

    /// Whether Direct touch can be offered as this computer's starting mode: Moonlight only, and
    /// not once the computer has said it doesn't take touch input (remembered from the last
    /// session). A computer that hasn't been connected to yet gets the benefit of the doubt; the
    /// session falls back to Touch if it turns out not to support it.
    var mayOfferDirectTouch: Bool {
        guard RemoteCapability.resolvedBackend(for: backend) == .moonlight else { return false }
        return UserDefaults.standard.object(forKey: Self.directTouchKey(id)) as? Bool ?? true
    }

    /// Records whether this computer reported touch support when a session started.
    static func rememberDirectTouch(_ supported: Bool, for id: UUID) {
        UserDefaults.standard.set(supported, forKey: directTouchKey(id))
    }
}
