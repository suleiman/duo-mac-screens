import Combine
import CoreVideo
import UIKit

/// One mirrored, controllable view of a remote computer, independent of the protocol behind it.
///
/// `StreamSession` implements it over Moonlight/GameStream; `VNCSession` implements it over
/// Apple Screen Sharing (VNC/RFB). `SessionController` owns one of these and drives it; the
/// desktop view, renderer and input layer all talk to it through this interface, so a backend
/// can be swapped without touching the UI or input mapping.
///
/// Everything is `@MainActor`: input and lifecycle are called from the UI, and the publishers
/// deliver on the main thread. Pixel coordinates are in the remote framebuffer's pixels, and
/// key codes are the app's PC/AT set-1 scancodes (see `Scancode`) — each backend translates
/// them to its own wire format, so the shared input layer never has to know which is in use.
@MainActor
protocol RemoteSession: AnyObject {
    // Observable state (read by the UI through `SessionController`).
    var phase: StreamSession.Phase { get }
    var statusText: String { get }
    var desktopSize: CGSize { get }
    var cursor: RemoteCursor { get }
    var poorConnection: Bool { get }
    var stats: StreamSession.Stats? { get }
    /// Why the last running session ended (0 = cleanly); used to decide whether to retry.
    var lastTermination: Int32 { get }
    /// True when the last connect attempt failed because the computer couldn't be reached at all
    /// (off, asleep, or off the network) rather than answering with an error. Set before `phase`
    /// changes to `.failed`, so phase observers can read it; cleared by the next `connect()`.
    var lastFailureWasUnreachable: Bool { get }
    /// Stream bitrate for the next connect (Moonlight only; a no-op elsewhere).
    var bitrateKbps: Int { get set }
    /// Called (coalesced, main thread) whenever a new frame is ready to draw.
    var onFrame: (() -> Void)? { get set }

    // Change signals for `SessionController` (same values as the properties above).
    var phasePublisher: AnyPublisher<StreamSession.Phase, Never> { get }
    var statusTextPublisher: AnyPublisher<String, Never> { get }
    var desktopSizePublisher: AnyPublisher<CGSize, Never> { get }
    var cursorPublisher: AnyPublisher<RemoteCursor, Never> { get }
    var poorConnectionPublisher: AnyPublisher<Bool, Never> { get }
    var statsPublisher: AnyPublisher<StreamSession.Stats?, Never> { get }

    // Lifecycle.
    func connect()
    func disconnect()
    func pauseForBackground()
    func startStats()
    func stopStats()

    // Frames.
    func latestFrame() -> (CVPixelBuffer, UInt64)?
    func snapshot(maxDimension: CGFloat) -> UIImage?

    // Input (remote framebuffer pixels; set-1 scancodes).
    func move(to p: CGPoint)
    func moveBy(dx: Int, dy: Int)
    func button(_ button: MouseButton, down: Bool, at p: CGPoint)
    func click(_ button: MouseButton, at p: CGPoint)
    func scroll(dx: Int, dy: Int, at p: CGPoint)
    func key(_ scancode: UInt32, down: Bool)
    func tap(_ scancode: UInt32)
    func type(_ text: String)
    func ctrlAltDel()

    // Direct touch: fingers sent as real touch contacts (Moonlight to a host that takes them).
    /// True while a running session's host accepts touch contacts.
    var supportsDirectTouch: Bool { get }
    /// One finger's contact. `id` stays the same from down to up; `pressure` is 0…1, 0 = unknown.
    func touch(_ phase: RemoteTouchPhase, id: UInt32, at p: CGPoint, pressure: CGFloat)
    /// Lifts every contact without acting on it (a local gesture took over, the mode changed).
    func cancelTouches()
}

/// What a finger did, for `RemoteSession.touch`.
enum RemoteTouchPhase {
    case down, move, up, cancel
}

enum DirectTouch {
    /// A point in remote framebuffer pixels as 0…1 of the desktop, which is how touch contacts
    /// are sent. `nil` until the desktop's size is known.
    static func normalized(_ p: CGPoint, in desktopSize: CGSize) -> CGPoint? {
        guard desktopSize.width > 0, desktopSize.height > 0 else { return nil }
        return CGPoint(x: min(max(p.x / desktopSize.width, 0), 1),
                       y: min(max(p.y / desktopSize.height, 0), 1))
    }
}
