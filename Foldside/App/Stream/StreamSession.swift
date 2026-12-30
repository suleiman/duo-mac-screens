import AVFoundation
import Combine
import CoreImage
import CoreVideo
import UIKit

/// The shape of the remote mouse cursor. Sunshine draws the cursor into the video,
/// so a stream never needs a separate one, but the desktop view supports it.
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

enum MouseButton {
    case left, right, middle
    var moonlight: Int32 {
        switch self {
        case .left: BUTTON_LEFT
        case .right: BUTTON_RIGHT
        case .middle: BUTTON_MIDDLE
        }
    }
}

/// One mirrored view of the PC's live console session, streamed from Sunshine over
/// GameStream (Moonlight's protocol). Publishes state for SwiftUI.
@MainActor
final class StreamSession: ObservableObject, RemoteSession {
    enum Phase: Equatable {
        case idle, connecting, connected, disconnected
        case needsPairing(String)
        case failed(String)

        var isActive: Bool { self == .connecting || self == .connected }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusText = ""
    @Published private(set) var desktopSize: CGSize = .zero
    @Published private(set) var cursor: RemoteCursor = .hidden
    @Published private(set) var poorConnection = false
    /// Why the last running stream ended (moonlight-common-c error; 0 = cleanly). Set before
    /// `phase` changes, so phase observers can read it.
    private(set) var lastTermination: Int32 = 0
    /// The last connect failed before Sunshine answered at all (see `RemoteSession`).
    private(set) var lastFailureWasUnreachable = false
    static var videoStalled: Int32 { ML_ERROR_NO_VIDEO_FRAME }

    /// Defaults key for the optional on-screen stats overlay (⋯ → View).
    static let statsOverlayKey = "stream.stats.overlay"

    /// A second's worth of live streaming numbers for the diagnostic overlay. Rates are
    /// derived from the change between two samples; `nil` until the second sample.
    struct Stats: Equatable {
        var receivedFps: Double
        var decodedFps: Double
        var decodeMs: Double
        var rttMs: Int
        var bitrateMbps: Double
        var framesDropped: Int
    }

    @Published private(set) var stats: Stats?
    private var statsTimer: Timer?
    private var statsPrev: (raw: MLStreamStats, at: Date)?

    /// Invoked on the main thread (coalesced) whenever a new frame is decoded.
    var onFrame: (() -> Void)?

    let connection: Connection
    /// Bitrate for the next connect. Starts from what worked last time and is lowered by
    /// `SessionController` when the network can't keep up (see `AdaptiveBitrate`).
    var bitrateKbps: Int
    /// An optional ceiling applied while the phone is easing off to save battery (see
    /// `BatteryMonitor`). The lower of this and `bitrateKbps` wins, and the frame rate is held to
    /// `cap.fps`. `SessionController` sets it from the power state; nil = full quality.
    struct BatteryCap: Equatable {
        var bitrateKbps: Int
        var fps: Int
    }
    var batteryCap: BatteryCap?
    private weak var store: ConnectionStore?
    private var task: Task<Void, Never>?
    private var streamID: UInt64 = 0
    private var heldKeys: Set<UInt16> = []

    init(connection: Connection, store: ConnectionStore) {
        self.connection = connection
        self.store = store
        bitrateKbps = AdaptiveBitrate.start(for: connection)
    }

    // MARK: RemoteSession publishers

    var phasePublisher: AnyPublisher<Phase, Never> { $phase.eraseToAnyPublisher() }
    var statusTextPublisher: AnyPublisher<String, Never> { $statusText.eraseToAnyPublisher() }
    var desktopSizePublisher: AnyPublisher<CGSize, Never> { $desktopSize.eraseToAnyPublisher() }
    var cursorPublisher: AnyPublisher<RemoteCursor, Never> { $cursor.eraseToAnyPublisher() }
    var poorConnectionPublisher: AnyPublisher<Bool, Never> { $poorConnection.eraseToAnyPublisher() }
    var statsPublisher: AnyPublisher<Stats?, Never> { $stats.eraseToAnyPublisher() }

    // MARK: Lifecycle

    /// The PC's sound plays through the speaker even with the ring/silent switch on, alongside
    /// other apps' audio, with a short output buffer to keep it in step with the picture.
    private static func activateAudioSession() {
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? audio.setPreferredIOBufferDuration(0.01)
            try audio.setActive(true)
        } catch {
            ml_log_line("Audio: couldn't start the audio session: \(error.localizedDescription)")
        }
    }

    func connect() {
        guard !phase.isActive else { return }
        phase = .connecting
        poorConnection = false
        lastTermination = 0
        lastFailureWasUnreachable = false
        supportsDirectTouch = false
        streamID = MoonlightEngine.shared.nextID()
        let id = streamID
        task = Task { [weak self] in await self?.run(id) }
    }

    func disconnect() {
        task?.cancel()
        task = nil
        stopStats()
        releaseAllKeys()
        cancelTouches()
        supportsDirectTouch = false
        MoonlightEngine.shared.stop(id: streamID)
        streamID = 0
        if phase.isActive { phase = .disconnected }
    }

    /// iOS suspends sockets in the background, so end the stream (the Desktop app keeps
    /// running on the PC) and rejoin it when the app comes back.
    func pauseForBackground() { disconnect() }

    private func status(_ s: String) {
        statusText = s
        ml_log_line(s)
    }

    private func run(_ id: UInt64) async {
        // Until Sunshine has answered once, an unreachable error means the PC itself is away.
        var serverAnswered = false
        do {
            guard let serverCert = store?.serverCertificate(for: connection.id) else {
                phase = .needsPairing("Pair this phone with Sunshine on \(connection.displayName) first.")
                return
            }
            status("Preparing this phone's certificate…")
            let connectionID = connection.id
            let identity = try await Task.detached { try ClientIdentity.load(for: connectionID) }.value
            let ep = connection.endpoint
            let client = GameStreamClient(host: ep.host, httpPort: ep.port, identity: identity, serverCertPEM: serverCert)

            status("Contacting Sunshine on \(ep.host)…")
            let info: ServerInfo
            do {
                info = try await client.serverInfo(https: true)
            } catch GameStreamError.notPaired {
                // Reachable over plain HTTP? Then the pairing is what's wrong.
                if (try? await client.serverInfo(https: false)) != nil {
                    phase = .needsPairing("Sunshine no longer recognises this phone. Pair it again.")
                    return
                }
                throw GameStreamError.unreachable("Can't reach Sunshine at \(ep.host). Is it running, and is Tailscale on?")
            }
            serverAnswered = true
            guard streamID == id, !Task.isCancelled else { return }
            guard info.paired else {
                phase = .needsPairing("Sunshine no longer recognises this phone. Pair it again.")
                return
            }

            status("Finding “\(connection.appName)” on the PC…")
            let apps = try await client.appList()
            let wanted = connection.appName.trimmingCharacters(in: .whitespaces)
            guard let app = apps.first(where: { $0.title.caseInsensitiveCompare(wanted) == .orderedSame })
                ?? apps.first(where: { $0.title.caseInsensitiveCompare("Desktop") == .orderedSame })
                ?? apps.first else {
                throw GameStreamError.badResponse("Sunshine has no apps. Add “Desktop” under Applications in its web UI.")
            }

            let key = Crypto.random(16)
            let keyID = Int32.random(in: 1...Int32.max)
            var iv = Data(count: 16)
            iv[0] = UInt8(truncatingIfNeeded: keyID >> 24)
            iv[1] = UInt8(truncatingIfNeeded: keyID >> 16)
            iv[2] = UInt8(truncatingIfNeeded: keyID >> 8)
            iv[3] = UInt8(truncatingIfNeeded: keyID)

            let mode = connection.streamMode
            // While easing off for battery, the lower of the two caps wins (bitrate and fps),
            // so a battery cap composes with the network-chosen rate instead of fighting it.
            let fps = min(mode.fps, batteryCap?.fps ?? mode.fps)
            let streamBitrate = min(bitrateKbps, batteryCap?.bitrateKbps ?? bitrateKbps)
            let resume = info.currentGame != 0
            status(resume ? "Rejoining the running session…" : "Starting \(app.title)…")
            let request = GameStreamClient.LaunchRequest(
                appID: app.id, width: mode.width, height: mode.height, fps: fps,
                remoteInputKey: key, remoteInputKeyID: keyID, playAudioOnPC: connection.playAudioOnPC)
            let rtspURL = try await client.launch(request, resume: resume)
            guard streamID == id, !Task.isCancelled else { return }

            status("Starting the video stream at \(AdaptiveBitrate.label(streamBitrate))…")
            let params = MoonlightEngine.Params(
                address: ep.host, appVersion: info.appVersion, gfeVersion: info.gfeVersion, rtspURL: rtspURL,
                codecModeSupport: info.codecModeSupport, width: mode.width, height: mode.height, fps: fps,
                bitrateKbps: streamBitrate, allowHEVC: connection.preferHEVC,
                playAudio: connection.playAudioOnPhone, key: key, iv: iv)
            if connection.playAudioOnPhone { Self.activateAudioSession() }
            let result = await MoonlightEngine.shared.start(id: id, params: params, session: self)
            guard streamID == id else { return }
            switch result {
            case .success:
                if phase == .connecting {
                    supportsDirectTouch = Self.hostTakesTouch
                    phase = .connected
                }
            case let .failure(message):
                phase = .failed(message)
            }
        } catch is CancellationError {
            return
        } catch {
            guard streamID == id else { return }
            ml_log_line("Failed: \(error.localizedDescription)")
            if case GameStreamError.notPaired = error {
                phase = .needsPairing("Sunshine no longer recognises this phone. Pair it again.")
            } else {
                if case GameStreamError.unreachable = error, !serverAnswered {
                    lastFailureWasUnreachable = true
                }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Called by the engine (main thread)

    fileprivate func engineStarted(_ id: UInt64) {
        guard id == streamID else { return }
        supportsDirectTouch = Self.hostTakesTouch
        phase = .connected
        statusText = ""
    }

    fileprivate func engineTerminated(_ id: UInt64, error: Int32) {
        guard id == streamID else { return }
        MoonlightEngine.shared.stop(id: id)
        streamID = 0
        releaseAllKeys()
        supportsDirectTouch = false
        lastTermination = error
        switch error {
        case 0:
            phase = .disconnected
        case ML_ERROR_NO_VIDEO_TRAFFIC:
            phase = .failed("No video arrived from the PC. UDP ports 47998–48000 may be blocked by a firewall.")
        case ML_ERROR_NO_VIDEO_FRAME:
            phase = .failed("The video stream stopped. The connection may be too slow; try a lower bitrate.")
        case ML_ERROR_PROTECTED_CONTENT:
            phase = .failed("The PC is showing protected content that can't be streamed.")
        default:
            phase = .failed("The stream ended unexpectedly (error \(error)).")
        }
    }

    fileprivate func engineVideoSize(_ id: UInt64, _ size: CGSize) {
        guard id == streamID else { return }
        desktopSize = size
    }

    fileprivate func engineFrame() { onFrame?() }

    fileprivate func enginePoor(_ id: UInt64, _ poor: Bool) {
        guard id == streamID else { return }
        poorConnection = poor
    }

    // MARK: Stats overlay

    /// Begins sampling `ml_stats()` about once a second and publishing `stats`. Idempotent.
    func startStats() {
        guard statsTimer == nil else { return }
        statsPrev = nil
        stats = nil
        sampleStats() // prime the first difference
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleStats() }
        }
        RunLoop.main.add(timer, forMode: .common)
        statsTimer = timer
    }

    func stopStats() {
        statsTimer?.invalidate()
        statsTimer = nil
        statsPrev = nil
        stats = nil
    }

    private func sampleStats() {
        var raw = MLStreamStats()
        ml_stats(&raw)
        let now = Date()
        defer { statsPrev = (raw, now) }
        guard let prev = statsPrev else { return }
        let dt = now.timeIntervalSince(prev.at)
        guard dt > 0 else { return }
        let decodedDelta = raw.frames_decoded &- prev.raw.frames_decoded
        let decodeUsDelta = raw.decode_time_us &- prev.raw.decode_time_us
        stats = Stats(
            receivedFps: Double(raw.frames_received &- prev.raw.frames_received) / dt,
            decodedFps: Double(decodedDelta) / dt,
            decodeMs: decodedDelta > 0 ? Double(decodeUsDelta) / Double(decodedDelta) / 1000 : 0,
            rttMs: Int(raw.rtt_ms),
            bitrateMbps: Double(raw.bitrate_kbps) / 1000,
            framesDropped: Int(raw.frames_dropped))
    }

    // MARK: Input (stream pixel coordinates)

    private var refSize: (Int16, Int16) {
        (Int16(clamping: Int(desktopSize.width)), Int16(clamping: Int(desktopSize.height)))
    }

    func move(to p: CGPoint) {
        guard desktopSize != .zero else { return }
        let (w, h) = refSize
        let x = Int16(clamping: Int(p.x.rounded(.down))), y = Int16(clamping: Int(p.y.rounded(.down)))
        _ = LiSendMousePositionEvent(min(max(x, 0), w - 1), min(max(y, 0), h - 1), w, h)
    }

    /// Relative motion (for pointer-locked use); positions are normally sent absolutely.
    func moveBy(dx: Int, dy: Int) {
        _ = LiSendMouseMoveEvent(Int16(clamping: dx), Int16(clamping: dy))
    }

    func button(_ button: MouseButton, down: Bool, at p: CGPoint) {
        move(to: p)
        _ = LiSendMouseButtonEvent(CChar(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), button.moonlight)
    }

    func click(_ button: MouseButton = .left, at p: CGPoint) {
        self.button(button, down: true, at: p)
        self.button(button, down: false, at: p)
    }

    /// Positive = scroll up / left. 120 = one wheel notch.
    func scroll(dx: Int, dy: Int, at p: CGPoint) {
        move(to: p)
        if dy != 0 { _ = LiSendHighResScrollEvent(Int16(clamping: dy)) }
        if dx != 0 { _ = LiSendHighResHScrollEvent(Int16(clamping: -dx)) } // GameStream: positive = right
    }

    func key(_ scancode: UInt32, down: Bool) {
        guard let vk = VirtualKey.from(scancode: scancode) else { return }
        if down { heldKeys.insert(vk) } else { heldKeys.remove(vk) }
        _ = LiSendKeyboardEvent(Int16(bitPattern: 0x8000 | vk),
                                CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), modifierFlags)
    }

    private var modifierFlags: CChar {
        var m: Int32 = 0
        if !heldKeys.isDisjoint(with: [VirtualKey.lshift, VirtualKey.rshift]) { m |= MODIFIER_SHIFT }
        if !heldKeys.isDisjoint(with: [VirtualKey.lcontrol, VirtualKey.rcontrol]) { m |= MODIFIER_CTRL }
        if !heldKeys.isDisjoint(with: [VirtualKey.lmenu, VirtualKey.rmenu]) { m |= MODIFIER_ALT }
        if !heldKeys.isDisjoint(with: [VirtualKey.lwin, VirtualKey.rwin]) { m |= MODIFIER_META }
        return CChar(truncatingIfNeeded: m)
    }

    func tap(_ scancode: UInt32) {
        key(scancode, down: true)
        key(scancode, down: false)
    }

    func type(_ text: String) {
        let length = UInt32(text.utf8.count)
        guard length > 0 else { return }
        _ = text.withCString { LiSendUtf8TextEvent($0, length) }
    }

    /// Windows only honours the real Ctrl+Alt+Del from the secure desktop; this sends the keys anyway.
    func ctrlAltDel() {
        key(Scancode.lctrl, down: true)
        key(Scancode.lalt, down: true)
        tap(Scancode.delete)
        key(Scancode.lalt, down: false)
        key(Scancode.lctrl, down: false)
    }

    private func releaseAllKeys() {
        for vk in heldKeys {
            _ = LiSendKeyboardEvent(Int16(bitPattern: 0x8000 | vk), CChar(KEY_ACTION_UP), 0)
        }
        heldKeys.removeAll()
    }

    // MARK: Direct touch

    /// True while a stream is running to a host that takes touch contacts. The host says so in
    /// its stream handshake: Sunshine on Windows does, older builds and Sunshine on a Mac don't.
    /// Set before `phase` becomes `.connected`, so phase observers can read it.
    private(set) var supportsDirectTouch = false

    private static var hostTakesTouch: Bool {
        LiGetHostFeatureFlags() & UInt32(LI_FF_PEN_TOUCH_EVENTS) != 0
    }

    func touch(_ touchPhase: RemoteTouchPhase, id: UInt32, at p: CGPoint, pressure: CGFloat) {
        guard supportsDirectTouch, let n = DirectTouch.normalized(p, in: desktopSize) else { return }
        let event: Int32
        switch touchPhase {
        case .down: event = LI_TOUCH_EVENT_DOWN
        case .move: event = LI_TOUCH_EVENT_MOVE
        case .up: event = LI_TOUCH_EVENT_UP
        case .cancel: event = LI_TOUCH_EVENT_CANCEL
        }
        // The contact's size and rotation aren't known, which the protocol allows for.
        _ = LiSendTouchEvent(UInt8(truncatingIfNeeded: event), id, Float(n.x), Float(n.y),
                             Float(min(max(pressure, 0), 1)), 0, 0, UInt16(truncatingIfNeeded: LI_ROT_UNKNOWN))
    }

    func cancelTouches() {
        guard supportsDirectTouch else { return }
        _ = LiSendTouchEvent(UInt8(truncatingIfNeeded: LI_TOUCH_EVENT_CANCEL_ALL), 0, 0, 0, 0, 0, 0,
                             UInt16(truncatingIfNeeded: LI_ROT_UNKNOWN))
    }

    // MARK: Frames

    /// The latest decoded frame (BGRA) and its generation counter.
    func latestFrame() -> (CVPixelBuffer, UInt64)? {
        var gen: UInt64 = 0
        guard let buf = ml_copy_frame(&gen) else { return nil }
        return (buf, gen)
    }

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Downscaled snapshot for the library card.
    func snapshot(maxDimension: CGFloat = 640) -> UIImage? {
        guard let buf = latestFrame()?.0 else { return nil }
        let w = CGFloat(CVPixelBufferGetWidth(buf)), h = CGFloat(CVPixelBufferGetHeight(buf))
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, maxDimension / max(w, h))
        let image = CIImage(cvPixelBuffer: buf).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = Self.ciContext.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Owns moonlight-common-c, which is a process-wide singleton. Start and stop run on one
/// serial queue; every stream has an id so a late stop can never end a newer stream.
final class MoonlightEngine: @unchecked Sendable {
    static let shared = MoonlightEngine()

    struct Params {
        var address: String
        var appVersion: String
        var gfeVersion: String
        var rtspURL: String?
        var codecModeSupport: Int
        var width: Int
        var height: Int
        var fps: Int
        var bitrateKbps: Int
        var allowHEVC: Bool
        var playAudio: Bool
        var key: Data
        var iv: Data
    }

    enum StartResult { case success, failure(String) }

    private let queue = DispatchQueue(label: "app.foldside.moonlight", qos: .userInitiated)
    private let lock = NSLock()
    private var counter: UInt64 = 0
    private var activeID: UInt64 = 0
    private var lastFailure: String?
    private var frameScheduled = false
    private weak var session: StreamSession?

    func nextID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return counter
    }

    @MainActor
    func start(id: UInt64, params: Params, session: StreamSession) async -> StartResult {
        await withCheckedContinuation { (cont: CheckedContinuation<StartResult, Never>) in
            queue.async { [self] in
                lock.lock()
                let leftover = activeID
                activeID = id
                lastFailure = nil
                self.session = session
                lock.unlock()
                // A stream whose session went away without stopping it: end it first,
                // since moonlight-common-c can only run one.
                if leftover != 0 { ml_stream_stop() }

                let cStrings = [params.address, params.appVersion, params.gfeVersion, params.rtspURL ?? ""].map { strdup($0) }
                var p = MLStreamParams()
                p.address = UnsafePointer(cStrings[0])
                p.app_version = UnsafePointer(cStrings[1])
                p.gfe_version = params.gfeVersion.isEmpty ? nil : UnsafePointer(cStrings[2])
                p.rtsp_session_url = params.rtspURL == nil ? nil : UnsafePointer(cStrings[3])
                p.server_codec_mode_support = Int32(truncatingIfNeeded: params.codecModeSupport)
                p.width = Int32(params.width)
                p.height = Int32(params.height)
                p.fps = Int32(params.fps)
                p.bitrate_kbps = Int32(params.bitrateKbps)
                p.allow_hevc = params.allowHEVC
                p.play_audio = params.playAudio
                withUnsafeMutableBytes(of: &p.remote_input_key) { dst in
                    params.key.withUnsafeBytes { dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(16))) }
                }
                withUnsafeMutableBytes(of: &p.remote_input_iv) { dst in
                    params.iv.withUnsafeBytes { dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(16))) }
                }

                let rc = ml_stream_start(&p, Self.callbacks())
                cStrings.forEach { free($0) }

                lock.lock()
                let failure = lastFailure
                if rc != 0, activeID == id { activeID = 0 }
                lock.unlock()
                if rc == 0 {
                    cont.resume(returning: .success)
                } else {
                    cont.resume(returning: .failure(Self.explain(failure, rc: rc)))
                }
            }
        }
    }

    /// Stops the stream with this id, if it's the one running (or starting).
    func stop(id: UInt64) {
        guard id != 0 else { return }
        lock.lock()
        let current = activeID == id
        lock.unlock()
        if current { ml_stream_interrupt() }
        queue.async { [self] in
            lock.lock()
            guard activeID == id else { lock.unlock(); return }
            activeID = 0
            lock.unlock()
            ml_stream_stop()
        }
    }

    private static func explain(_ failure: String?, rc: Int32) -> String {
        guard let failure else { return "The stream couldn't start (error \(rc))." }
        return failure + " Make sure Sunshine's ports (TCP 47984, 47989, 48010; UDP 47998–48000, 48010) are allowed through the PC's firewall."
    }

    // MARK: C callbacks (moonlight-common-c threads)

    private func withSession(_ body: @escaping @MainActor (StreamSession, UInt64) -> Void) {
        lock.lock()
        let id = activeID
        let s = session
        lock.unlock()
        guard let s, id != 0 else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { body(s, id) } }
    }

    private static func callbacks() -> MLCallbacks {
        var cb = MLCallbacks()
        cb.userdata = nil
        cb.on_stage_failed = { _, name, error in
            let stage = name.map { String(cString: $0) } ?? "A connection step"
            let e = MoonlightEngine.shared
            e.lock.lock()
            e.lastFailure = "\(stage) failed (error \(error))."
            e.lock.unlock()
        }
        cb.on_started = { _ in
            MoonlightEngine.shared.withSession { s, id in s.engineStarted(id) }
        }
        cb.on_terminated = { _, error in
            MoonlightEngine.shared.withSession { s, id in s.engineTerminated(id, error: error) }
        }
        cb.on_video_size = { _, w, h in
            MoonlightEngine.shared.withSession { s, id in s.engineVideoSize(id, CGSize(width: Int(w), height: Int(h))) }
        }
        cb.on_frame = { _ in
            let e = MoonlightEngine.shared
            e.lock.lock()
            let schedule = !e.frameScheduled
            e.frameScheduled = true
            e.lock.unlock()
            guard schedule else { return }
            DispatchQueue.main.async {
                e.lock.lock()
                e.frameScheduled = false
                let s = e.session
                e.lock.unlock()
                MainActor.assumeIsolated { s?.engineFrame() }
            }
        }
        cb.on_poor_connection = { _, poor in
            MoonlightEngine.shared.withSession { s, id in s.enginePoor(id, poor) }
        }
        return cb
    }
}
