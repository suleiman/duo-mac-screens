import Foundation

/// The remote-desktop protocol a saved host speaks.
///
/// - `moonlight`: GameStream to Sunshine (the original backend) — mirrors the PC/Mac's live
///   console session with hardware video decoding.
/// - `screenSharing`: Apple Screen Sharing (VNC/RFB on TCP 5900). Reaches the macOS login
///   window and any user on the physical console, where Sunshine's injected input is discarded.
enum RemoteBackend: String, Codable, CaseIterable, Identifiable {
    case moonlight
    case screenSharing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .moonlight: "Moonlight"
        case .screenSharing: "Screen Sharing"
        }
    }

    var symbol: String {
        switch self {
        case .moonlight: "play.tv"
        case .screenSharing: "macwindow.on.rectangle"
        }
    }
}

/// The one place that decides which backends this build and OS can run, so the UI and the
/// session layer agree. Both backends are available on every device Foldside supports
/// (iOS 17+): Moonlight always, and Screen Sharing over the Network framework (iOS 12+) with
/// Core Video framebuffer rendering. If a future build or OS can only run one, narrow it here
/// and the per-host protocol toggle hides itself automatically.
enum RemoteCapability {
    static var moonlightSupported: Bool { true }
    static var screenSharingSupported: Bool { true }

    /// True only where both backends work, so the per-host protocol picker should be shown.
    static var canChooseBackend: Bool { moonlightSupported && screenSharingSupported }

    /// The backend to actually use for a host: its chosen one if supported, otherwise whichever
    /// backend this build can run. Keeps a host usable even where its saved protocol isn't.
    static func resolvedBackend(for backend: RemoteBackend) -> RemoteBackend {
        switch backend {
        case .screenSharing: return screenSharingSupported ? .screenSharing : .moonlight
        case .moonlight: return moonlightSupported ? .moonlight : .screenSharing
        }
    }
}

/// The macOS account name and password for Apple Screen Sharing, kept only in the Keychain
/// (never in `Connection`, prefs, logs or analytics). One entry per saved host.
enum ScreenSharingCredentials {
    private static func userAccount(_ id: UUID) -> String { "ss-user-" + id.uuidString }
    private static func passAccount(_ id: UUID) -> String { "ss-pass-" + id.uuidString }

    static func username(for id: UUID) -> String {
        guard let data = Keychain.getData(account: userAccount(id)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func password(for id: UUID) -> String {
        guard let data = Keychain.getData(account: passAccount(id)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func hasCredentials(for id: UUID) -> Bool {
        !username(for: id).isEmpty && !password(for: id).isEmpty
    }

    static func save(username: String, password: String, for id: UUID) {
        Keychain.setData(Data(username.utf8), account: userAccount(id))
        Keychain.setData(Data(password.utf8), account: passAccount(id))
    }

    static func clear(for id: UUID) {
        Keychain.delete(account: userAccount(id))
        Keychain.delete(account: passAccount(id))
    }
}
