import CoreVideo
import Foundation
import Network

/// Why an RFB session ended or couldn't start. `VNCSession` turns these into the messages the
/// user sees, so the cases map to the failures the proposal calls out.
enum RFBError: Error {
    case unreachable(String)        // can't open the TCP connection (Mac off, Tailscale down)
    case refused                    // port 5900 refused — Screen Sharing is probably off
    case needCredentials            // no account name / password saved yet
    case authFailed(String)         // the Mac rejected the account name or password
    case unsupportedSecurity([Int]) // the Mac only offered security types we don't implement
    case protocolError(String)      // malformed or unexpected server message
    case io(String)                 // socket error mid-session
    case closed                     // the server closed the connection
}

/// The remote screen as a single BGRA `CVPixelBuffer`, updated in place by the RFB read loop and
/// handed to the Metal renderer. One writer (the read loop) and one reader (the renderer) with a
/// lock around the swap; partial overwrites can tear a frame but never crash, which matches how a
/// video decoder's surfaces are reused.
final class VNCFramebuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private(set) var width = 0
    private(set) var height = 0
    private var generation: UInt64 = 0

    /// Allocates a fresh (black) framebuffer of the given size.
    func resize(width w: Int, height h: Int) {
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { return }
        lock.lock()
        defer { lock.unlock() }
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pb) * h)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        buffer = pb
        width = w
        height = h
        generation += 1
    }

    /// Copies a Raw-encoded rectangle (BGRA, 4 bytes/pixel) into the framebuffer.
    func blitRaw(x: Int, y: Int, w: Int, h: Int, _ pixels: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        guard let pb = buffer, x >= 0, y >= 0, w > 0, h > 0,
              x + w <= width, y + h <= height, pixels.count >= w * h * 4 else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return }
        let dstBPR = CVPixelBufferGetBytesPerRow(pb)
        let srcBPR = w * 4
        pixels.withUnsafeBufferPointer { src in
            guard let s0 = src.baseAddress else { return }
            for row in 0..<h {
                let dstRow = base + (y + row) * dstBPR + x * 4
                let srcRow = s0 + row * srcBPR
                memcpy(dstRow, srcRow, srcBPR)
                // The wire's 4th byte is undefined padding; force opaque alpha so snapshots
                // (CIImage) and any alpha-aware path render correctly. The shader ignores it.
                var i = 3
                while i < srcBPR { dstRow[i] = 0xFF; i += 4 }
            }
        }
    }

    /// CopyRect: move an on-screen rectangle to (x, y). Via a temporary so overlaps are safe.
    func copyRect(srcX: Int, srcY: Int, x: Int, y: Int, w: Int, h: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let pb = buffer, w > 0, h > 0,
              srcX >= 0, srcY >= 0, srcX + w <= width, srcY + h <= height,
              x >= 0, y >= 0, x + w <= width, y + h <= height else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        var temp = [UInt8](repeating: 0, count: w * h * 4)
        temp.withUnsafeMutableBufferPointer { tmp in
            guard let t0 = tmp.baseAddress else { return }
            for row in 0..<h {
                memcpy(t0 + row * w * 4, base + (srcY + row) * bpr + srcX * 4, w * 4)
            }
            for row in 0..<h {
                memcpy(base + (y + row) * bpr + x * 4, t0 + row * w * 4, w * 4)
            }
        }
    }

    func bump() {
        lock.lock(); generation += 1; lock.unlock()
    }

    /// The current frame and its generation, for the renderer. Retains the buffer under the lock.
    func current() -> (CVPixelBuffer, UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard let pb = buffer else { return nil }
        return (pb, generation)
    }
}

/// An RFB (VNC) client connection to Apple Screen Sharing: the TCP transport, the version and
/// security handshake with Apple's Diffie-Hellman auth (type 30), and the framebuffer-update
/// read loop. Networking runs on its own queue; callbacks fire on that queue, so `VNCSession`
/// hops to the main actor before touching UI state.
final class RFBConnection: @unchecked Sendable {
    // Callbacks (invoked on the connection's queue).
    var onConnected: (() -> Void)?
    var onResize: ((Int, Int) -> Void)?
    var onFrameUpdated: (() -> Void)?
    var onError: ((RFBError) -> Void)?
    var onClosed: (() -> Void)?

    let framebuffer: VNCFramebuffer

    private let host: String
    private let port: Int
    private let username: String
    private let password: String
    private let queue = DispatchQueue(label: "app.foldside.rfb")
    private var connection: NWConnection?
    private var started = false
    private var finished = false
    private var stopped = false
    private var replyMinor = 8

    init(host: String, port: Int, username: String, password: String, framebuffer: VNCFramebuffer) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.framebuffer = framebuffer
    }

    // MARK: Lifecycle

    func start() {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(exactly: port) ?? 5900) else {
            finish(.unreachable("bad port"))
            return
        }
        let params = NWParameters.tcp
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.beginRun()
            case let .waiting(error):
                // The port isn't accepting a connection (refused, no route). Don't sit through
                // the Network framework's long retry — surface it now.
                self.finish(Self.mapNWError(error))
            case let .failed(error):
                self.finish(Self.mapNWError(error))
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func stop() {
        stopped = true
        finished = true
        connection?.cancel()
        connection = nil
    }

    /// Queues an input event (PointerEvent / KeyEvent). Safe to call from any thread.
    func sendInput(_ bytes: [UInt8]) {
        connection?.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func beginRun() {
        guard !started else { return }
        started = true
        Task { [weak self] in await self?.run() }
    }

    private func run() async {
        do {
            try await handshake()
            if finished { return }
            onConnected?()
            try await messageLoop()
            finish(nil)
        } catch let e as RFBError {
            finish(e)
        } catch {
            finish(.io(error.localizedDescription))
        }
    }

    private func finish(_ error: RFBError?) {
        if finished { return }
        finished = true
        let wasStopped = stopped
        connection?.cancel()
        connection = nil
        if wasStopped { return }
        if let error {
            onError?(error)
        } else {
            onClosed?()
        }
    }

    private static func mapNWError(_ error: NWError) -> RFBError {
        if case let .posix(code) = error, code == .ECONNREFUSED {
            return .refused
        }
        return .unreachable(error.localizedDescription)
    }

    // MARK: Handshake

    private func handshake() async throws {
        // 1. ProtocolVersion. Apple speaks "RFB 003.889"; we answer 3.8 (or match older servers).
        let serverVersion = try await recv(12)
        let serverMinor = Self.parseMinor(serverVersion)
        replyMinor = serverMinor >= 7 ? 8 : serverMinor
        try await sendSync(Array(String(format: "RFB 003.%03d\n", replyMinor).utf8))

        // 2. Security type.
        let securityType: Int
        if replyMinor >= 7 {
            let count = Int(try await recv(1)[0])
            if count == 0 {
                throw RFBError.protocolError(try await readReason())
            }
            let offered = (try await recv(count)).map { Int($0) }
            securityType = try chooseSecurity(offered)
            try await sendSync([UInt8(securityType)])
        } else {
            let value = be32(try await recv(4), 0)
            securityType = Int(value)
            if securityType == 0 { throw RFBError.protocolError(try await readReason()) }
            if securityType != 1 { throw RFBError.unsupportedSecurity([securityType]) }
        }

        // 3. Authenticate.
        switch securityType {
        case 1: // None
            if replyMinor >= 8 { try await readSecurityResult() }
        case 30: // Apple Diffie-Hellman
            try await appleDHAuth()
            try await readSecurityResult()
        default:
            throw RFBError.unsupportedSecurity([securityType])
        }

        // 4. ClientInit — shared (1), so we don't disconnect whoever's already on the console.
        try await sendSync([1])

        // 5. ServerInit: size, pixel format, desktop name.
        let head = try await recv(24)
        let w = be16(head, 0), h = be16(head, 2)
        let nameLen = Int(be32(head, 20))
        if nameLen > 0 { _ = try await recv(min(nameLen, 4096)) }
        if nameLen > 4096 { _ = try await recv(nameLen - 4096) }
        framebuffer.resize(width: w, height: h)
        onResize?(w, h)

        // 6. Ask for BGRA pixels, 7. advertise the encodings we decode, 8. request the first frame.
        try await sendSync(Self.setPixelFormatMessage())
        try await sendSync(Self.setEncodingsMessage())
        try await sendSync(Self.framebufferUpdateRequest(incremental: false, w: w, h: h))
    }

    private func chooseSecurity(_ offered: [Int]) throws -> Int {
        if offered.contains(30) {
            guard !username.isEmpty, !password.isEmpty else { throw RFBError.needCredentials }
            return 30
        }
        if offered.contains(1) { return 1 }
        throw RFBError.unsupportedSecurity(offered)
    }

    private func appleDHAuth() async throws {
        let generator = UInt16(be16(try await recv(2), 0))
        let keyLen = be16(try await recv(2), 0)
        guard keyLen > 0, keyLen <= 1024 else { throw RFBError.protocolError("bad DH key length") }
        let prime = try await recv(keyLen)
        let serverPub = try await recv(keyLen)
        guard let response = Self.appleDHResponse(generator: generator, prime: prime,
                                                  serverPub: serverPub, username: username,
                                                  password: password) else {
            throw RFBError.authFailed("")
        }
        try await sendSync(response.creds + response.clientPub)
    }

    private func readSecurityResult() async throws {
        let code = be32(try await recv(4), 0)
        guard code == 0 else {
            let reason = replyMinor >= 8 ? (try? await readReason()) ?? "" : ""
            throw RFBError.authFailed(reason)
        }
    }

    private func readReason() async throws -> String {
        let len = Int(be32(try await recv(4), 0))
        guard len > 0 else { return "" }
        let bytes = try await recv(min(len, 4096))
        if len > 4096 { _ = try? await recv(len - 4096) }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Message loop

    private func messageLoop() async throws {
        while !finished {
            let type = try await recv(1)[0]
            switch type {
            case 0: try await handleFramebufferUpdate()
            case 1: try await handleColourMap()
            case 2: break // Bell — nothing to do
            case 3: try await handleServerCutText()
            default: throw RFBError.protocolError("unknown server message \(type)")
            }
        }
    }

    private func handleFramebufferUpdate() async throws {
        _ = try await recv(1) // padding
        let rects = be16(try await recv(2), 0)
        for _ in 0..<rects {
            let header = try await recv(12)
            let x = be16(header, 0), y = be16(header, 2)
            let w = be16(header, 4), h = be16(header, 6)
            let encoding = Int32(bitPattern: be32(header, 8))
            switch encoding {
            case 0: // Raw
                let pixels = try await recv(w * h * 4)
                framebuffer.blitRaw(x: x, y: y, w: w, h: h, pixels)
            case 1: // CopyRect
                let src = try await recv(4)
                framebuffer.copyRect(srcX: be16(src, 0), srcY: be16(src, 2), x: x, y: y, w: w, h: h)
            case -223: // DesktopSize pseudo-encoding
                framebuffer.resize(width: w, height: h)
                onResize?(w, h)
            default:
                throw RFBError.protocolError("unsupported encoding \(encoding)")
            }
        }
        framebuffer.bump()
        onFrameUpdated?()
        // Keep frames flowing: ask for the next incremental update of the whole screen.
        try await sendSync(Self.framebufferUpdateRequest(incremental: true,
                                                         w: framebuffer.width, h: framebuffer.height))
    }

    private func handleColourMap() async throws {
        _ = try await recv(1)               // padding
        _ = try await recv(2)               // first colour
        let count = be16(try await recv(2), 0)
        if count > 0 { _ = try await recv(count * 6) } // we use true colour; ignore
    }

    private func handleServerCutText() async throws {
        _ = try await recv(3)               // padding
        let len = Int(be32(try await recv(4), 0))
        if len > 0 { _ = try await recv(len) } // the Mac's clipboard; not surfaced yet
    }

    // MARK: Transport

    private func recv(_ n: Int) async throws -> [UInt8] {
        guard n > 0 else { return [] }
        guard let conn = connection else { throw RFBError.closed }
        return try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: RFBError.io(error.localizedDescription))
                } else if let data, data.count == n {
                    cont.resume(returning: [UInt8](data))
                } else {
                    cont.resume(throwing: RFBError.closed)
                }
            }
        }
    }

    private func sendSync(_ bytes: [UInt8]) async throws {
        guard let conn = connection else { throw RFBError.closed }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: RFBError.io(error.localizedDescription)) }
                else { cont.resume() }
            })
        }
    }

    // MARK: Parsing / message builders

    private func be16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) << 8 | Int(b[o + 1]) }

    private func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }

    private static func parseMinor(_ version: [UInt8]) -> Int {
        // "RFB 003.00x\n" — the minor is the three digits after the dot (bytes 8..10).
        guard version.count >= 11 else { return 3 }
        var n = 0
        for i in 8...10 {
            let d = Int(version[i]) - 48
            if d < 0 || d > 9 { return 3 }
            n = n * 10 + d
        }
        return n
    }

    private static func setPixelFormatMessage() -> [UInt8] {
        // 32-bit little-endian true colour: bytes in memory are B, G, R, (pad) — i.e. 32BGRA.
        var m: [UInt8] = [0, 0, 0, 0]       // type + 3 padding
        m += [32, 24, 0, 1]                 // bpp, depth, big-endian=0, true-colour=1
        m += [0, 255, 0, 255, 0, 255]       // red-max, green-max, blue-max (u16 each)
        m += [16, 8, 0]                     // red-shift, green-shift, blue-shift
        m += [0, 0, 0]                      // padding
        return m
    }

    private static func setEncodingsMessage() -> [UInt8] {
        let encodings: [Int32] = [-223, 1, 0] // DesktopSize pseudo, CopyRect, Raw
        var m: [UInt8] = [2, 0]             // type + 1 padding
        m += [UInt8(encodings.count >> 8), UInt8(encodings.count & 0xFF)]
        for e in encodings {
            let u = UInt32(bitPattern: e)
            m += [UInt8(u >> 24 & 0xFF), UInt8(u >> 16 & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u & 0xFF)]
        }
        return m
    }

    private static func framebufferUpdateRequest(incremental: Bool, w: Int, h: Int) -> [UInt8] {
        let width = UInt16(clamping: w), height = UInt16(clamping: h)
        return [3, incremental ? 1 : 0, 0, 0, 0, 0,
                UInt8(width >> 8), UInt8(width & 0xFF),
                UInt8(height >> 8), UInt8(height & 0xFF)]
    }

    private static func appleDHResponse(generator: UInt16, prime: [UInt8], serverPub: [UInt8],
                                        username: String, password: String)
        -> (creds: [UInt8], clientPub: [UInt8])? {
        let keyLen = prime.count
        guard keyLen > 0, serverPub.count == keyLen else { return nil }
        var creds = [UInt8](repeating: 0, count: 128)
        var clientPub = [UInt8](repeating: 0, count: keyLen)
        let rc = prime.withUnsafeBufferPointer { pp in
            serverPub.withUnsafeBufferPointer { sp in
                username.withCString { uc in
                    password.withCString { pc in
                        creds.withUnsafeMutableBufferPointer { cb in
                            clientPub.withUnsafeMutableBufferPointer { kb in
                                mlc_apple_dh_auth(generator, pp.baseAddress, keyLen, sp.baseAddress,
                                                  uc, pc, cb.baseAddress, kb.baseAddress)
                            }
                        }
                    }
                }
            }
        }
        return rc == 0 ? (creds, clientPub) : nil
    }
}
