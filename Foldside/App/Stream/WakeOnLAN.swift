import Darwin
import Foundation

/// Sends a Wake-on-LAN "magic packet" to power on a sleeping PC. The packet is 6 bytes of 0xFF
/// followed by the target's MAC address repeated 16 times (102 bytes); a network card listening
/// for it wakes the machine. Foldside sends it as a UDP broadcast on the current network and, if
/// the host resolves, as a unicast to it.
///
/// Reliable on the same LAN as the PC. Best-effort over Tailscale or the internet, where a subnet
/// router (or Tailscale's own wake) has to forward the broadcast — so it may not reach a PC that's
/// away. The MAC is entered by the user (shown on the PC with `getmac`); nothing is needed on the PC.
enum WakeOnLAN {
    /// WOL's conventional "discard" port. The card wakes on the payload, not the port, so any works.
    static let port: UInt16 = 9

    enum WakeError: Error { case badMAC }

    /// Parses "AA:BB:CC:DD:EE:FF" (colon- or dash-separated, or bare hex) into its 6 bytes; `nil`
    /// if it isn't exactly 12 hex digits.
    static func parseMAC(_ mac: String) -> [UInt8]? {
        let hex = mac.filter { $0.isHexDigit }
        guard hex.count == 12 else { return nil }
        var bytes: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<next], radix: 16) else { return nil }
            bytes.append(byte)
            i = next
        }
        return bytes
    }

    /// The 102-byte magic packet for a 6-byte MAC.
    static func magicPacket(for mac: [UInt8]) -> Data {
        var data = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { data.append(contentsOf: mac) }
        return data
    }

    /// Builds the magic packet and sends it to the limited broadcast address and (if given) the
    /// host. Throws `WakeError.badMAC` if the MAC doesn't parse; a send that fails on one network
    /// path is ignored, since another path may still deliver it. Blocks briefly on name
    /// resolution — call it off the main thread.
    static func wake(mac: String, host: String?) throws {
        guard let bytes = parseMAC(mac) else { throw WakeError.badMAC }
        let packet = magicPacket(for: bytes)
        send(packet, toHost: "255.255.255.255", broadcast: true)
        if let host, !host.isEmpty { send(packet, toHost: host, broadcast: false) }
    }

    /// Sends one UDP datagram to every address `host` resolves to, on `port`.
    private static func send(_ packet: Data, toHost host: String, broadcast: Bool) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0 else { return }
        defer { freeaddrinfo(info) }

        var node = info
        while let n = node {
            let fd = socket(n.pointee.ai_family, n.pointee.ai_socktype, n.pointee.ai_protocol)
            if fd >= 0 {
                if broadcast {
                    var on: Int32 = 1
                    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
                }
                _ = packet.withUnsafeBytes { raw in
                    sendto(fd, raw.baseAddress, raw.count, 0, n.pointee.ai_addr, n.pointee.ai_addrlen)
                }
                close(fd)
            }
            node = n.pointee.ai_next
        }
    }
}
