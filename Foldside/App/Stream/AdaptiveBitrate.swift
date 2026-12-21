import Foundation

/// Keeps the stream inside what the network can carry. A stream sent faster than the Wi-Fi
/// or Tailscale path allows doesn't just lose frames: packets queue up until the delay reaches
/// seconds and the stream dies. So on a slow network the session reconnects at a lower bitrate,
/// and the next session starts from the last rate that worked, climbing back up after a
/// session that ran smoothly.
enum AdaptiveBitrate {
    static let floorKbps = 3000

    private static func key(_ c: Connection) -> String { "adaptiveBitrate.\(c.id.uuidString)" }

    /// Where the next stream starts: the last rate the network managed, never above the
    /// connection's own setting.
    static func start(for c: Connection) -> Int {
        let cap = c.effectiveBitrateKbps
        let saved = UserDefaults.standard.integer(forKey: key(c))
        return saved > 0 ? min(saved, cap) : cap
    }

    static func lowered(from kbps: Int) -> Int {
        max(floorKbps, Int(Double(kbps) * 0.6 / 500) * 500)
    }

    /// The bitrate ceiling while easing off to save battery — the same 60% step the slow-network
    /// path uses, measured from the connection's own setting. The lower of this and the rate the
    /// network settled on wins, so a battery cap never fights the network adapter.
    static func batteryCap(for c: Connection) -> Int {
        lowered(from: c.effectiveBitrateKbps)
    }

    /// Frame-rate ceiling while easing off for battery. A 60fps HEVC decode is one of the heaviest
    /// things the phone does, so halving it to 30 saves the most for the least visible change.
    static let batteryFpsCap = 30

    static func raised(from kbps: Int, for c: Connection) -> Int {
        min(c.effectiveBitrateKbps, Int(Double(kbps) * 1.3 / 500) * 500)
    }

    static func remember(_ kbps: Int, for c: Connection) {
        if kbps >= c.effectiveBitrateKbps {
            UserDefaults.standard.removeObject(forKey: key(c))
        } else {
            UserDefaults.standard.set(kbps, forKey: key(c))
        }
    }

    static func label(_ kbps: Int) -> String {
        kbps % 1000 == 0 ? "\(kbps / 1000) Mbps" : String(format: "%.1f Mbps", Double(kbps) / 1000)
    }
}
