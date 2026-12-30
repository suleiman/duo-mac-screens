import Combine
import CoreImage
import CoreVideo
import UIKit

/// Runs the hop to the main actor for an RFB callback that fires on the connection's queue.
private func dispatchMain(_ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
}

/// A `RemoteSession` over Apple Screen Sharing (VNC/RFB). It owns an `RFBConnection`, publishes
/// the same state the UI reads from Moonlight, exposes the framebuffer as a `CVPixelBuffer` for
/// the shared Metal renderer, and translates the shared input layer's scancodes and pixel
/// coordinates into RFB pointer and key events.
///
/// Known limits (see README): this reaches the console and the macOS login window, which is what
/// the proposal needs. It does *not* trigger Apple's "log in as yourself" separate virtual
/// session — that's an undocumented, Apple-only extension no third-party RFB client can start —
/// and it carries no audio (RFB has none). Authentication is Apple's Diffie-Hellman (type 30);
/// the legacy VNC-password type isn't implemented, so a Mac offering only that shows a clear
/// unsupported-security error.
@MainActor
final class VNCSession: ObservableObject, RemoteSession {
    @Published private(set) var phase: StreamSession.Phase = .idle
    @Published private(set) var statusText = ""
    @Published private(set) var desktopSize: CGSize = .zero
    @Published private(set) var cursor: RemoteCursor = .hidden
    @Published private(set) var poorConnection = false
    @Published private(set) var stats: StreamSession.Stats?
    private(set) var lastTermination: Int32 = 0
    /// The last connect couldn't open a connection to the Mac at all (see `RemoteSession`).
    private(set) var lastFailureWasUnreachable = false

    /// Screen Sharing has no adjustable bitrate; kept to satisfy `RemoteSession`.
    var bitrateKbps: Int {
        get { 0 }
        set { _ = newValue }
    }
    var onFrame: (() -> Void)?

    var phasePublisher: AnyPublisher<StreamSession.Phase, Never> { $phase.eraseToAnyPublisher() }
    var statusTextPublisher: AnyPublisher<String, Never> { $statusText.eraseToAnyPublisher() }
    var desktopSizePublisher: AnyPublisher<CGSize, Never> { $desktopSize.eraseToAnyPublisher() }
    var cursorPublisher: AnyPublisher<RemoteCursor, Never> { $cursor.eraseToAnyPublisher() }
    var poorConnectionPublisher: AnyPublisher<Bool, Never> { $poorConnection.eraseToAnyPublisher() }
    var statsPublisher: AnyPublisher<StreamSession.Stats?, Never> { $stats.eraseToAnyPublisher() }

    private let connection: Connection
    private var rfb: RFBConnection?
    private var framebuffer: VNCFramebuffer?

    // Input state (RFB framebuffer pixels).
    private var pointer: CGPoint = .zero
    private var buttonMask: UInt8 = 0
    private var heldKeysyms: Set<UInt32> = []
    private var scrollAccX = 0
    private var scrollAccY = 0

    init(connection: Connection) {
        self.connection = connection
    }

    private var hostLabel: String { connection.screenSharingEndpoint.host }

    private func status(_ s: String) {
        statusText = s
        ml_log_line(s)
    }

    // MARK: Lifecycle

    func connect() {
        guard !phase.isActive else { return }
        phase = .connecting
        lastTermination = 0
        lastFailureWasUnreachable = false
        let ep = connection.screenSharingEndpoint
        let user = ScreenSharingCredentials.username(for: connection.id)
        let pass = ScreenSharingCredentials.password(for: connection.id)
        guard !user.isEmpty, !pass.isEmpty else {
            phase = .failed("Add this Mac's account name and password first — Edit ▸ Screen Sharing.")
            return
        }
        status("Connecting to Screen Sharing on \(ep.host)…")
        let fb = VNCFramebuffer()
        framebuffer = fb
        buttonMask = 0
        heldKeysyms.removeAll()
        pointer = .zero

        let rfb = RFBConnection(host: ep.host, port: ep.port, username: user, password: pass, framebuffer: fb)
        rfb.onConnected = { dispatchMain { [weak self] in
            guard let self, self.phase.isActive else { return }
            self.status("Waiting for the Mac's screen…")
        } }
        rfb.onResize = { w, h in dispatchMain { [weak self] in
            self?.desktopSize = CGSize(width: w, height: h)
        } }
        rfb.onFrameUpdated = { dispatchMain { [weak self] in
            guard let self else { return }
            if self.phase == .connecting { self.phase = .connected; self.statusText = "" }
            self.onFrame?()
        } }
        rfb.onError = { error in dispatchMain { [weak self] in
            self?.fail(error)
        } }
        rfb.onClosed = { dispatchMain { [weak self] in
            guard let self, self.phase.isActive else { return }
            self.phase = .disconnected
        } }
        self.rfb = rfb
        rfb.start()
    }

    private func fail(_ error: RFBError) {
        rfb = nil
        if case .unreachable = error { lastFailureWasUnreachable = true }
        phase = .failed(message(for: error))
    }

    func disconnect() {
        rfb?.stop()
        rfb = nil
        buttonMask = 0
        heldKeysyms.removeAll()
        if phase.isActive { phase = .disconnected }
    }

    func pauseForBackground() { disconnect() }

    // Screen Sharing has no stats overlay; these keep the protocol satisfied.
    func startStats() {}
    func stopStats() {}

    private func message(for error: RFBError) -> String {
        switch error {
        case .unreachable:
            return "Can't reach \(hostLabel). Is the Mac on, and is Tailscale connected?"
        case .refused:
            return "Screen Sharing isn't answering on \(hostLabel). Turn it on in System Settings ▸ "
                + "General ▸ Sharing ▸ Screen Sharing on the Mac, and check Tailscale."
        case .needCredentials:
            return "Add this Mac's account name and password — Edit ▸ Screen Sharing."
        case let .authFailed(reason):
            let detail = reason.isEmpty ? "" : " (\(reason))"
            return "Screen Sharing rejected the account name or password\(detail). Check them in Edit."
        case let .unsupportedSecurity(types):
            let list = types.map(String.init).joined(separator: ", ")
            return "This Mac offered only sign-in methods Foldside can't use (security type \(list)). "
                + "Connect with a macOS account name and password (Apple authentication)."
        case let .protocolError(what):
            return "Screen Sharing sent something unexpected (\(what))."
        case let .io(what):
            return "The Screen Sharing connection dropped (\(what))."
        case .closed:
            return "The Mac closed the Screen Sharing connection."
        }
    }

    // MARK: Frames

    func latestFrame() -> (CVPixelBuffer, UInt64)? { framebuffer?.current() }

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    func snapshot(maxDimension: CGFloat) -> UIImage? {
        guard let buf = framebuffer?.current()?.0 else { return nil }
        let w = CGFloat(CVPixelBufferGetWidth(buf)), h = CGFloat(CVPixelBufferGetHeight(buf))
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, maxDimension / max(w, h))
        let image = CIImage(cvPixelBuffer: buf).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = Self.ciContext.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Input

    private func clampPointer(_ p: CGPoint) -> CGPoint {
        guard desktopSize.width > 0, desktopSize.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, 0), desktopSize.width - 1),
                       y: min(max(p.y, 0), desktopSize.height - 1))
    }

    private func sendPointer() {
        guard let rfb, desktopSize.width > 0 else { return }
        let x = UInt16(clamping: Int(pointer.x.rounded(.down)))
        let y = UInt16(clamping: Int(pointer.y.rounded(.down)))
        rfb.sendInput([5, buttonMask, UInt8(x >> 8), UInt8(x & 0xFF), UInt8(y >> 8), UInt8(y & 0xFF)])
    }

    func move(to p: CGPoint) {
        pointer = clampPointer(p)
        sendPointer()
    }

    func moveBy(dx: Int, dy: Int) {
        pointer = clampPointer(CGPoint(x: pointer.x + CGFloat(dx), y: pointer.y + CGFloat(dy)))
        sendPointer()
    }

    private func bit(for button: MouseButton) -> UInt8 {
        switch button {
        case .left: 0x01   // button 1
        case .middle: 0x02 // button 2
        case .right: 0x04  // button 3
        }
    }

    func button(_ button: MouseButton, down: Bool, at p: CGPoint) {
        pointer = clampPointer(p)
        let b = bit(for: button)
        if down { buttonMask |= b } else { buttonMask &= ~b }
        sendPointer()
    }

    func click(_ button: MouseButton, at p: CGPoint) {
        self.button(button, down: true, at: p)
        self.button(button, down: false, at: p)
    }

    func scroll(dx: Int, dy: Int, at p: CGPoint) {
        pointer = clampPointer(p)
        // RFB has no high-resolution wheel: turn accumulated motion into discrete notch clicks
        // (button 4 up / 5 down, 6 left / 7 right). Positive dy = up, matching Moonlight.
        scrollAccY += dy
        let stepsY = scrollAccY / 40
        scrollAccY -= stepsY * 40
        if stepsY != 0 { wheel(stepsY > 0 ? 0x08 : 0x10, times: min(abs(stepsY), 8)) }

        scrollAccX += dx
        let stepsX = scrollAccX / 40
        scrollAccX -= stepsX * 40
        if stepsX != 0 { wheel(stepsX > 0 ? 0x40 : 0x20, times: min(abs(stepsX), 8)) }
    }

    private func wheel(_ bitMask: UInt8, times: Int) {
        guard let rfb, desktopSize.width > 0 else { return }
        let x = UInt16(clamping: Int(pointer.x.rounded(.down)))
        let y = UInt16(clamping: Int(pointer.y.rounded(.down)))
        let xh = UInt8(x >> 8), xl = UInt8(x & 0xFF), yh = UInt8(y >> 8), yl = UInt8(y & 0xFF)
        for _ in 0..<times {
            rfb.sendInput([5, buttonMask | bitMask, xh, xl, yh, yl]) // wheel down
            rfb.sendInput([5, buttonMask, xh, xl, yh, yl])           // wheel up
        }
    }

    private func sendKey(_ keysym: UInt32, down: Bool) {
        guard let rfb else { return }
        rfb.sendInput([4, down ? 1 : 0, 0, 0,
                       UInt8(keysym >> 24 & 0xFF), UInt8(keysym >> 16 & 0xFF),
                       UInt8(keysym >> 8 & 0xFF), UInt8(keysym & 0xFF)])
    }

    func key(_ scancode: UInt32, down: Bool) {
        guard let keysym = VNCKeyMap.keysym(for: scancode) else { return }
        if down { heldKeysyms.insert(keysym) } else { heldKeysyms.remove(keysym) }
        sendKey(keysym, down: down)
    }

    func tap(_ scancode: UInt32) {
        key(scancode, down: true)
        key(scancode, down: false)
    }

    func type(_ text: String) {
        for scalar in text.unicodeScalars {
            let keysym = VNCKeyMap.keysym(for: scalar)
            sendKey(keysym, down: true)
            sendKey(keysym, down: false)
        }
    }

    func ctrlAltDel() {
        sendKey(0xFFE3, down: true) // Control_L
        sendKey(0xFFE9, down: true) // Alt_L
        sendKey(0xFFFF, down: true) // Delete
        sendKey(0xFFFF, down: false)
        sendKey(0xFFE9, down: false)
        sendKey(0xFFE3, down: false)
    }

    // Screen Sharing carries a pointer and keys only, so there is no Direct touch.
    var supportsDirectTouch: Bool { false }
    func touch(_ phase: RemoteTouchPhase, id: UInt32, at p: CGPoint, pressure: CGFloat) {}
    func cancelTouches() {}
}
