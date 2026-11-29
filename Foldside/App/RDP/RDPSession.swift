import UIKit

/// The shape of the remote mouse cursor.
enum RemoteCursor: Equatable {
    case hidden
    case systemDefault
    case image(CGImage, hotspot: CGPoint)

    static func == (a: RemoteCursor, b: RemoteCursor) -> Bool {
        switch (a, b) {
        case (.hidden, .hidden), (.systemDefault, .systemDefault): return true
        case let (.image(i1, h1), .image(i2, h2)): return i1 === i2 && h1 == h2
        default: return false
        }
    }
}

struct CertificatePrompt: Identifiable {
    let id = UUID()
    let host: String
    let port: UInt16
    let commonName: String
    let subject: String
    let issuer: String
    let fingerprint: String
    let changed: Bool
    fileprivate let reply: @MainActor (RDPCertDecision) -> Void

    @MainActor func trust() { reply(RDP_CERT_ACCEPT_PERMANENTLY) }
    @MainActor func trustOnce() { reply(RDP_CERT_ACCEPT_ONCE) }
    @MainActor func reject() { reply(RDP_CERT_REJECT) }
}

/// One live Remote Desktop session. Owns the C bridge; publishes state for SwiftUI.
@MainActor
final class RDPSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, connected, disconnected
        case failed(String)

        var isActive: Bool { self == .connecting || self == .connected }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var desktopSize: CGSize = .zero
    @Published private(set) var cursor: RemoteCursor = .systemDefault
    @Published var certificatePrompt: CertificatePrompt?

    /// Invoked on the main thread (coalesced) whenever new pixels are available.
    var onFrame: (() -> Void)?
    /// Invoked when the server warps the pointer (remote coordinates).
    var onServerCursorPosition: ((CGPoint) -> Void)?

    let connection: Connection
    private let password: String?
    private let gatewayPassword: String?
    private let configDirectory: URL

    private let sink: BridgeSink
    private let bridge: OpaquePointer

    init(connection: Connection, password: String?, gatewayPassword: String?, configDirectory: URL) {
        self.connection = connection
        self.password = password
        self.gatewayPassword = gatewayPassword
        self.configDirectory = configDirectory
        try? FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)

        let sink = BridgeSink()
        self.sink = sink
        // The bridge holds a +1 on the sink; released after rdp_bridge_free.
        let cb = makeBridgeCallbacks(userdata: Unmanaged.passRetained(sink).toOpaque())
        guard let b = rdp_bridge_new(cb) else { fatalError("rdp_bridge_new failed (out of memory)") }
        self.bridge = b
        sink.session = self
    }

    deinit {
        let b = bridge
        let sink = self.sink
        sink.cancelPendingPrompt()
        rdp_bridge_disconnect(b)
        // Joining the network thread can take a moment; never block the main thread on it.
        DispatchQueue.global(qos: .utility).async {
            rdp_bridge_free(b)
            Unmanaged.passUnretained(sink).release()
        }
    }

    // MARK: Lifecycle

    /// - Parameter pixelSize: initial remote desktop size in pixels.
    func connect(pixelSize: CGSize, scalePercent: Int) {
        guard !phase.isActive else { return }
        phase = .connecting
        let endpoint = connection.endpoint
        let strings = CStrings()
        var p = RDPConnectParams()
        p.host = strings.add(endpoint.host)
        p.port = UInt16(clamping: endpoint.port)
        p.username = strings.add(connection.username)
        p.password = strings.add(password ?? "")
        p.domain = strings.add(connection.domain)
        p.width = Int32(pixelSize.width.rounded())
        p.height = Int32(pixelSize.height.rounded())
        p.scale_percent = UInt32(clamping: scalePercent)
        p.dynamic_resolution = connection.resolution == .matchScreen
        p.prefer_quality = connection.quality == .best
        p.h264 = connection.useH264
        p.admin_session = connection.adminSession
        p.config_dir = strings.add(configDirectory.path)
        p.client_name = strings.add(String(UIDevice.current.name.prefix(15)))
        if !connection.gatewayHost.isEmpty {
            p.gateway_host = strings.add(connection.gatewayHost)
            p.gateway_port = UInt16(clamping: connection.gatewayPort)
            if !connection.gatewayUsername.isEmpty {
                p.gateway_username = strings.add(connection.gatewayUsername)
                p.gateway_password = strings.add(gatewayPassword ?? "")
            }
        }
        let ok = rdp_bridge_connect(bridge, &p)
        strings.free()
        if !ok { phase = .failed("Couldn't start the connection.") }
    }

    func disconnect() {
        sink.cancelPendingPrompt()
        certificatePrompt = nil
        rdp_bridge_disconnect(bridge)
    }

    // MARK: Input (remote pixel coordinates)

    func sendMouse(_ flags: Int, at p: CGPoint) {
        rdp_bridge_send_mouse(bridge, UInt16(truncatingIfNeeded: flags), Int32(p.x.rounded(.down)), Int32(p.y.rounded(.down)))
    }

    func move(to p: CGPoint) { sendMouse(Int(RDP_PTR_MOVE), at: p) }

    func button(_ button: MouseButton, down: Bool, at p: CGPoint) {
        sendMouse(button.flag | (down ? Int(RDP_PTR_DOWN) : 0), at: p)
    }

    func click(_ button: MouseButton = .left, at p: CGPoint) {
        move(to: p)
        self.button(button, down: true, at: p)
        self.button(button, down: false, at: p)
    }

    /// Positive = scroll up / left. 120 = one wheel notch.
    func scroll(dx: Int, dy: Int, at p: CGPoint) {
        let x = Int32(p.x), y = Int32(p.y)
        if dy != 0 { rdp_bridge_send_wheel(bridge, Int32(clamping: dy), false, x, y) }
        if dx != 0 { rdp_bridge_send_wheel(bridge, Int32(clamping: dx), true, x, y) }
    }

    func key(_ scancode: UInt32, down: Bool) { rdp_bridge_send_scancode(bridge, scancode, down) }

    func tap(_ scancode: UInt32) {
        key(scancode, down: true)
        key(scancode, down: false)
    }

    func type(_ text: String) {
        for unit in text.utf16 {
            rdp_bridge_send_unicode(bridge, unit, true)
            rdp_bridge_send_unicode(bridge, unit, false)
        }
    }

    func ctrlAltDel() { rdp_bridge_send_ctrl_alt_del(bridge) }

    func requestResize(pixelSize: CGSize, scalePercent: Int) {
        guard connection.resolution == .matchScreen else { return }
        rdp_bridge_request_resize(bridge, Int32(pixelSize.width.rounded()), Int32(pixelSize.height.rounded()),
                                  UInt32(clamping: scalePercent))
    }

    func setSuppressOutput(_ suppress: Bool) { rdp_bridge_set_suppress_output(bridge, suppress) }

    // MARK: Frame access

    /// Runs `body` with the latest frame locked. Keep it short — it blocks the network thread's painter.
    @discardableResult
    func withFrame<T>(_ body: (RDPFrame) -> T) -> T? {
        var frame = RDPFrame()
        guard rdp_bridge_lock_frame(bridge, &frame) else { return nil }
        defer { rdp_bridge_unlock_frame(bridge) }
        return body(frame)
    }

    /// Downscaled snapshot for the library card.
    func snapshot(maxDimension: CGFloat = 640) -> UIImage? {
        let image: CGImage? = withFrame { (f: RDPFrame) -> CGImage? in
            guard f.width > 0, f.height > 0, let px = f.pixels else { return nil }
            let scale = min(1, maxDimension / CGFloat(max(f.width, f.height)))
            let w = Int(CGFloat(f.width) * scale), h = Int(CGFloat(f.height) * scale)
            guard let src = CGContext(data: UnsafeMutableRawPointer(mutating: px), width: Int(f.width),
                                      height: Int(f.height), bitsPerComponent: 8, bytesPerRow: Int(f.stride),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                  let full = src.makeImage(),
                  let dst = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return nil }
            dst.interpolationQuality = .high
            dst.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
            return dst.makeImage()
        } ?? nil
        return image.map { UIImage(cgImage: $0) }
    }

    // MARK: Called by the sink on the main thread

    fileprivate func apply(state: RDPState, message: String?) {
        switch state {
        case RDP_STATE_CONNECTING: phase = .connecting
        case RDP_STATE_CONNECTED: phase = .connected
        case RDP_STATE_DISCONNECTED: phase = .disconnected
        case RDP_STATE_FAILED: phase = .failed(message ?? "The connection failed.")
        default: break
        }
        if state != RDP_STATE_CONNECTING && state != RDP_STATE_CONNECTED { certificatePrompt = nil }
    }

    fileprivate func apply(size: CGSize) { desktopSize = size }
    fileprivate func apply(cursor: RemoteCursor) { self.cursor = cursor }
    fileprivate func frameReady() { onFrame?() }
    fileprivate func serverMovedCursor(_ p: CGPoint) { onServerCursorPosition?(p) }
}

enum MouseButton {
    case left, right, middle
    var flag: Int {
        switch self {
        case .left: Int(RDP_PTR_BUTTON1)
        case .right: Int(RDP_PTR_BUTTON2)
        case .middle: Int(RDP_PTR_BUTTON3)
        }
    }
}

// MARK: - Bridge sink (network thread → main thread)

/// Receives C callbacks on the network thread. Never touches UI directly.
private final class BridgeSink: @unchecked Sendable {
    weak var session: RDPSession?

    private let lock = NSLock()
    private var frameScheduled = false
    private var pendingPrompt: DispatchSemaphore?
    private var pendingDecision: RDPCertDecision = RDP_CERT_REJECT

    static func from(_ ud: UnsafeMutableRawPointer?) -> BridgeSink {
        Unmanaged<BridgeSink>.fromOpaque(ud!).takeUnretainedValue()
    }

    func state(_ s: RDPState, message: String?) {
        onMain { [weak self] in self?.session?.apply(state: s, message: message) }
    }

    func resize(_ w: Int, _ h: Int) {
        onMain { [weak self] in self?.session?.apply(size: CGSize(width: w, height: h)) }
    }

    func frame() {
        lock.lock()
        let schedule = !frameScheduled
        frameScheduled = true
        lock.unlock()
        guard schedule else { return }
        onMain { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.frameScheduled = false
            self.lock.unlock()
            self.session?.frameReady()
        }
    }

    func cursor(_ px: UnsafePointer<UInt8>?, _ w: Int, _ h: Int, _ hx: Int, _ hy: Int) {
        let shape: RemoteCursor
        if let px, w > 0, h > 0 {
            let data = Data(bytes: px, count: w * h * 4) // only valid during the callback
            if let provider = CGDataProvider(data: data as CFData),
               let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                 space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
                shape = .image(img, hotspot: CGPoint(x: hx, y: hy))
            } else {
                shape = .systemDefault
            }
        } else {
            shape = w < 0 ? .systemDefault : .hidden
        }
        onMain { [weak self] in self?.session?.apply(cursor: shape) }
    }

    func cursorPosition(_ x: Int, _ y: Int) {
        onMain { [weak self] in self?.session?.serverMovedCursor(CGPoint(x: x, y: y)) }
    }

    /// Blocks the network thread until the user answers the trust prompt.
    func verify(host: String, port: UInt16, commonName: String, subject: String, issuer: String,
                fingerprint: String, changed: Bool) -> RDPCertDecision {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        pendingPrompt = sem
        pendingDecision = RDP_CERT_REJECT
        lock.unlock()

        onMain { [weak self] in
            guard let self, let session = self.session else { self?.resolve(RDP_CERT_REJECT); return }
            session.certificatePrompt = CertificatePrompt(
                host: host, port: port, commonName: commonName, subject: subject, issuer: issuer,
                fingerprint: fingerprint, changed: changed,
                reply: { [weak self, weak session] decision in
                    session?.certificatePrompt = nil
                    self?.resolve(decision)
                })
        }
        sem.wait()
        lock.lock()
        let d = pendingDecision
        pendingPrompt = nil
        lock.unlock()
        return d
    }

    private func resolve(_ d: RDPCertDecision) {
        lock.lock()
        let sem = pendingPrompt
        pendingDecision = d
        lock.unlock()
        sem?.signal()
    }

    func cancelPendingPrompt() { resolve(RDP_CERT_REJECT) }
}

/// Hop to the main queue (FIFO, unlike unstructured Tasks) and run main-actor code.
private func onMain(_ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
}

/// Builds the C callback table outside any actor: these run on the network thread.
private func makeBridgeCallbacks(userdata: UnsafeMutableRawPointer) -> RDPCallbacks {
    var cb = RDPCallbacks()
    cb.userdata = userdata
    cb.on_state = { ud, state, msg in
        BridgeSink.from(ud).state(state, message: msg.map { String(cString: $0) })
    }
    cb.on_resize = { ud, w, h in BridgeSink.from(ud).resize(Int(w), Int(h)) }
    cb.on_frame = { ud in BridgeSink.from(ud).frame() }
    cb.on_cursor = { ud, px, w, h, hx, hy in
        BridgeSink.from(ud).cursor(px, Int(w), Int(h), Int(hx), Int(hy))
    }
    cb.on_cursor_position = { ud, x, y in BridgeSink.from(ud).cursorPosition(Int(x), Int(y)) }
    cb.on_verify_certificate = { ud, host, port, cn, subject, issuer, fp, changed in
        BridgeSink.from(ud).verify(
            host: host.map { String(cString: $0) } ?? "", port: port,
            commonName: cn.map { String(cString: $0) } ?? "",
            subject: subject.map { String(cString: $0) } ?? "",
            issuer: issuer.map { String(cString: $0) } ?? "",
            fingerprint: fp.map { String(cString: $0) } ?? "",
            changed: changed)
    }
    return cb
}

/// Keeps strdup'd C strings alive for the duration of one C call.
private final class CStrings {
    private var pointers: [UnsafeMutablePointer<CChar>] = []

    func add(_ s: String) -> UnsafePointer<CChar>? {
        guard let p = strdup(s) else { return nil }
        pointers.append(p)
        return UnsafePointer(p)
    }

    func free() {
        for p in pointers {
            memset(p, 0, strlen(p)) // passwords shouldn't linger
            Foundation.free(p)
        }
        pointers.removeAll()
    }
}
