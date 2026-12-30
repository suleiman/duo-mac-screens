import Combine
import Photos
import SwiftUI
import UIKit

/// How the device is being held. iOS has no public hinge-angle API, so on iPhone Duo
/// we infer folded vs unfolded from the screen size (see `DuoSpec`), pick a sensible
/// default layout, and remember whatever the user chooses per posture + orientation.
enum Posture: String {
    case folded    // a regular iPhone
    case cover     // iPhone Duo closed: the 5.4″ cover screen (1398 × 2034 px)
    case unfolded  // iPhone Duo open: the 7.6″ inner screen (1878 × 2670 px), hinge across the middle
    case tablet    // iPad — big screen, no hinge

    /// `nativePixels` is the physical panel the window is on, which tells the Duo's two
    /// screens apart even when the window size alone would not.
    init(screenSize: CGSize, nativePixels: CGSize?,
         idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom) {
        if idiom == .pad {
            self = .tablet
        } else if let px = nativePixels, DuoSpec.matches(px, DuoSpec.innerPixels) {
            self = .unfolded
        } else if let px = nativePixels, DuoSpec.matches(px, DuoSpec.coverPixels) {
            self = .cover
        } else {
            self = min(screenSize.width, screenSize.height) >= DuoSpec.unfoldedMinSidePoints ? .unfolded : .folded
        }
    }

    var hasHinge: Bool { self == .unfolded }

    var label: String {
        switch self {
        case .folded: "iPhone"
        case .cover: "Closed (cover screen)"
        case .unfolded: "Open (inner screen)"
        case .tablet: "iPad"
        }
    }
}

enum SessionLayout: String, CaseIterable, Identifiable {
    /// Desktop fills the screen; controls float.
    case full
    /// Desktop on the top half, trackpad + keys on the bottom half — like a tiny laptop.
    case laptop
    var id: String { rawValue }
    var label: String { self == .full ? "Full screen" : "Laptop" }
    var symbol: String { self == .full ? "rectangle.inset.filled" : "laptopcomputer" }
}

@MainActor
final class SessionController: ObservableObject {
    let connection: Connection
    let session: any RemoteSession
    let input: InputController
    let desktopView: DesktopView
    private(set) lazy var keyStrip: KeyStripView = {
        let k = KeyStripView(input: input)
        k.onHideKeyboard = { [weak self] in self?.setKeyboard(visible: false) }
        k.onPaste = { [weak self] in self?.paste() }
        return k
    }()

    @Published var inputMode: InputMode { didSet { desktopView.inputMode = inputMode } }
    /// The computer takes real touch input (known once the session is running), so Direct touch
    /// is offered next to Touch and Trackpad.
    @Published private(set) var directTouchAvailable = false
    /// Speech typed into the PC (the mic on the laptop keyboard, or ⋯ → Send ▸ Dictate).
    let dictation: Dictation
    // Republished from `dictation`, so the session's views only observe the controller.
    @Published private(set) var dictating = false
    @Published private(set) var dictationText = ""
    @Published private(set) var layout: SessionLayout = .full
    @Published private(set) var keyboardVisible = false
    @Published private(set) var posture: Posture = .folded
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var remoteResolution: CGSize = .zero
    // Session state republished here so the UI observes the controller, not whichever backend
    // (Moonlight or Screen Sharing) is behind `session`.
    @Published private(set) var phase: StreamSession.Phase = .idle
    @Published private(set) var statusText = ""
    @Published private(set) var poorConnection = false
    @Published private(set) var stats: StreamSession.Stats?
    /// Tap a window to zoom to just that window (needs the Foldside helper on the PC).
    @Published var windowFocus = UserDefaults.standard.bool(forKey: "windowFocus") {
        didSet { windowFocusChanged() }
    }
    /// A short message shown over the desktop (helper missing, etc.).
    @Published private(set) var notice: String?
    private var focusTask: Task<Void, Never>?
    private var focusPoll: Timer?
    private var pollInFlight = false
    private var noticeTask: Task<Void, Never>?

    private weak var store: ConnectionStore?
    private var bag = Set<AnyCancellable>()
    private var started = false
    private var screenSize: CGSize = .zero
    private var wentToBackgroundWhileConnected = false
    private var userDisconnected = false

    init(connection: Connection, store: ConnectionStore) {
        self.connection = connection
        self.store = store
        // The capability check picks the backend to actually run, so a host whose saved protocol
        // isn't available in this build still opens with whichever one is.
        switch RemoteCapability.resolvedBackend(for: connection.backend) {
        case .screenSharing: session = VNCSession(connection: connection)
        case .moonlight: session = StreamSession(connection: connection, store: store)
        }
        inputMode = connection.defaultInputMode
        let input = InputController()
        self.input = input
        desktopView = DesktopView(input: input)
        dictation = Dictation()
        // — all stored properties initialized; self is usable from here —
        input.session = session
        desktopView.session = session
        desktopView.inputMode = connection.defaultInputMode
        desktopView.commandSendsControl = UserDefaults.standard.bool(forKey: "commandSendsControl")
        desktopView.pointerSpeed = CGFloat(UserDefaults.standard.object(forKey: "pointerSpeed") as? Double ?? 1)
        desktopView.keyStrip = keyStrip
        desktopView.onKeyboardToggleRequest = { [weak self] in self?.toggleKeyboard() }
        desktopView.onZoomChanged = { [weak self] z in self?.zoom = z }
        desktopView.onSizeChange = { [weak self] size in self?.desktopAreaChanged(size) }
        desktopView.onClick = { [weak self] p in self?.clicked(at: p) }
        desktopView.onTapOutsideFocus = { [weak self] in self?.desktopView.setFocus(nil) }
        desktopView.onPaste = { [weak self] in self?.paste() }

        session.desktopSizePublisher
            .sink { [weak self] size in
                self?.desktopView.setDesktopSize(size)
                self?.remoteResolution = size
            }
            .store(in: &bag)
        session.cursorPublisher
            .sink { [weak self] _ in DispatchQueue.main.async { self?.desktopView.updateCursorLayer() } }
            .store(in: &bag)
        session.phasePublisher
            .sink { [weak self] phase in
                self?.phase = phase
                self?.phaseChanged(phase)
            }
            .store(in: &bag)
        session.poorConnectionPublisher
            .removeDuplicates()
            .sink { [weak self] poor in
                self?.poorConnection = poor
                self?.poorConnectionChanged(poor)
            }
            .store(in: &bag)
        session.statusTextPublisher
            .sink { [weak self] text in self?.statusText = text }
            .store(in: &bag)
        session.statsPublisher
            .sink { [weak self] stats in self?.stats = stats }
            .store(in: &bag)
        setUpBatteryMonitor()
        setUpDictation()
    }

    // MARK: Input mode

    /// The input modes to offer for this session. Direct touch is only there when the computer
    /// takes touch input (or while it is the saved starting mode and that isn't known yet).
    var availableInputModes: [InputMode] {
        InputMode.available(directTouch: directTouchAvailable || inputMode == .direct)
    }

    /// The dock's input button: on to the next available mode.
    func cycleInputMode() {
        inputMode = inputMode.next(in: availableInputModes)
    }

    /// Called once the session is running, when the computer has said whether it takes touch
    /// input. A computer that doesn't (an older Sunshine, a Mac, Screen Sharing) never shows
    /// Direct touch, and a saved starting mode of Direct touch falls back to Touch.
    private func directTouchSupportKnown() {
        let supported = session.supportsDirectTouch
        directTouchAvailable = supported
        if session is StreamSession { Connection.rememberDirectTouch(supported, for: connection.id) }
        if inputMode != inputMode.resolved(directTouch: supported) {
            inputMode = inputMode.resolved(directTouch: supported)
            showNotice("Direct touch isn't available on this computer. Using Touch instead.")
        }
    }

    // MARK: Dictate

    private var dictationQueue: [String] = []
    private var dictationTask: Task<Void, Never>?

    private func setUpDictation() {
        dictation.onCommit = { [weak self] text in self?.typeDictated(text) }
        dictation.onNotice = { [weak self] text in self?.showNotice(text) }
        dictation.$isListening
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] listening in
                self?.dictating = listening
                Haptics.shared.play(listening ? .latch : .up)
            }
            .store(in: &bag)
        dictation.$partial
            .sink { [weak self] text in self?.dictationText = text }
            .store(in: &bag)
    }

    /// Starts or stops listening. Each finished phrase is typed into the PC as Unicode text.
    func toggleDictation() {
        if !dictating, session.phase != .connected { return }
        dictation.toggle()
    }

    /// Types a dictated phrase and a space after it, in the same paced pieces a paste uses.
    private func typeDictated(_ text: String) {
        let pieces = Self.typingChunks(text + " ")
        // A short phrase with nothing waiting goes out at once, so a key pressed right after
        // (which stops the dictation) can't overtake it.
        if dictationTask == nil, pieces.count == 1 {
            session.type(pieces[0])
            return
        }
        dictationQueue += pieces
        guard dictationTask == nil else { return }
        dictationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.session.phase == .connected, !self.dictationQueue.isEmpty else { break }
                self.session.type(self.dictationQueue.removeFirst())
                if !self.dictationQueue.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
            }
            self?.dictationQueue.removeAll()
            self?.dictationTask = nil
        }
    }

    /// Breaks text on character boundaries so a single Unicode event never overruns Sunshine.
    private static func typingChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var chunk = ""
        for ch in text {
            chunk.append(ch)
            if chunk.utf8.count >= 200 { chunks.append(chunk); chunk = "" }
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    // MARK: Slow network

    private var poorTimer: Timer?
    private var lastPoorAt: Date?
    private var connectedAt: Date?
    private var autoSteps = 0

    /// The stream has been struggling: once it has been poor for a few seconds straight,
    /// reconnect at a lower bitrate before the backlog grows into seconds of delay.
    private func poorConnectionChanged(_ poor: Bool) {
        poorTimer?.invalidate()
        poorTimer = nil
        guard poor else { return }
        lastPoorAt = Date()
        poorTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session.poorConnection, self.session.phase == .connected else { return }
                self.stepDown(reconnectNow: true)
            }
        }
    }

    /// Lowers the bitrate for the next connect (and remembers it). Returns false at the floor.
    @discardableResult
    private func stepDown(reconnectNow: Bool) -> Bool {
        let current = session.bitrateKbps
        let lower = AdaptiveBitrate.lowered(from: current)
        guard lower < current, autoSteps < 4 else { return false }
        autoSteps += 1
        session.bitrateKbps = lower
        AdaptiveBitrate.remember(lower, for: connection)
        ml_log_line("Slow network: bitrate \(current) -> \(lower) kbps")
        showNotice("Slow network. Reconnecting at \(AdaptiveBitrate.label(lower))…")
        if reconnectNow {
            session.disconnect()
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                self?.reconnect(keepingSteps: true)
            }
        }
        return true
    }

    /// After a session that ran smoothly for a while, let the next one try a higher bitrate.
    private func creditSmoothSession() {
        guard let since = connectedAt else { return }
        connectedAt = nil
        let smoothFor = Date().timeIntervalSince(max(since, lastPoorAt ?? since))
        guard smoothFor > 180, session.bitrateKbps < connection.effectiveBitrateKbps else { return }
        AdaptiveBitrate.remember(AdaptiveBitrate.raised(from: session.bitrateKbps, for: connection), for: connection)
    }

    // MARK: Battery-aware low power

    private var batteryMonitor: BatteryMonitor?
    private var batteryEaseOff = false
    private var shownBatteryNotice = false

    /// Low Power streaming (Settings ▸ Connection), on by default. Only Moonlight has an
    /// adjustable bitrate and frame rate, so Screen Sharing never eases off.
    private var lowPowerStreamingEnabled: Bool {
        UserDefaults.standard.object(forKey: "lowPowerStreaming") as? Bool ?? true
    }
    private var batteryThresholdPercent: Int {
        UserDefaults.standard.object(forKey: "lowPowerStreamingThreshold") as? Int ?? 20
    }

    /// Starts watching the power state (if enabled) and eases the stream down while the phone is
    /// in Low Power Mode or the battery is low, restoring it when charging or recovered. The cap
    /// is applied through the same reconnect path the slow-network adapter uses.
    private func setUpBatteryMonitor() {
        guard lowPowerStreamingEnabled, session is StreamSession else { return }
        let monitor = BatteryMonitor(thresholdPercent: batteryThresholdPercent)
        monitor.easeOffPublisher
            .removeDuplicates()
            .sink { [weak self] easeOff in self?.batteryEaseOffChanged(easeOff) }
            .store(in: &bag)
        batteryMonitor = monitor
    }

    private func batteryEaseOffChanged(_ easeOff: Bool) {
        batteryEaseOff = easeOff
        applyBatteryCap()
        // Only act on a running stream; the cap set above is honoured by the next connect anyway.
        guard session.phase == .connected else { return }
        noteBatteryEaseOffIfNeeded()
        // Renegotiate the live stream at the new cap (easing off) or back to full quality.
        session.disconnect()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.reconnect(keepingSteps: true)
        }
    }

    private func applyBatteryCap() {
        guard let stream = session as? StreamSession else { return }
        stream.batteryCap = batteryEaseOff
            ? StreamSession.BatteryCap(bitrateKbps: AdaptiveBitrate.batteryCap(for: connection),
                                       fps: AdaptiveBitrate.batteryFpsCap)
            : nil
    }

    /// Shows the one-time "Easing off to save battery" note the first time the stream eases off
    /// during this session (whether it kicked in mid-stream or the stream started eased off).
    private func noteBatteryEaseOffIfNeeded() {
        guard batteryEaseOff, !shownBatteryNotice, session.phase == .connected else { return }
        shownBatteryNotice = true
        showNotice("Easing off to save battery.")
    }

    // MARK: Screen / posture

    /// Called with the full window size (not just the desktop area).
    func screenChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != screenSize else { return }
        screenSize = size
        let screen = desktopView.window?.windowScene?.screen
            ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        let newPosture = Posture(screenSize: size, nativePixels: screen?.nativeBounds.size)
        posture = newPosture
        var line = "Screen: window \(Int(size.width))×\(Int(size.height)) pt"
        if let screen {
            line += ", display \(Int(screen.bounds.width))×\(Int(screen.bounds.height)) pt"
                + ", native \(Int(screen.nativeBounds.width))×\(Int(screen.nativeBounds.height)) px @\(screen.nativeScale)x"
        }
        ml_log_line(line + ", posture \(newPosture.rawValue)")
        let remembered = UserDefaults.standard.string(forKey: layoutKey).flatMap(SessionLayout.init(rawValue:))
        withAnimation(.snappy) { layout = remembered ?? defaultLayout }
    }

    /// Any phone held in portrait starts as a laptop: the PC's screen in the lid, keyboard and
    /// trackpad below. On an open iPhone Duo the split lands on the fold. Landscape and iPad
    /// start full screen. (A closed Duo shows the back of the lid instead; see `SessionScreen`.)
    private var defaultLayout: SessionLayout {
        posture != .tablet && screenSize.height > screenSize.width ? .laptop : .full
    }

    /// Where the lid ends and the keyboard deck begins, from the top of the window.
    /// On an unfolded Duo it sits exactly on the hinge so nothing is drawn across the fold;
    /// elsewhere the window is split in half, like the pictures of a laptop it imitates.
    func laptopSplit(for size: CGSize) -> CGFloat {
        if posture.hasHinge, DuoSpec.hinge(in: size).axis == .horizontal {
            return DuoSpec.hinge(in: size).position
        }
        return (size.height / 2).rounded()
    }

    /// Version 2 of the key: the laptop layout changed, so earlier choices start over.
    private var layoutKey: String {
        let orientation = screenSize.width > screenSize.height ? "landscape" : "portrait"
        return "layout.v2.\(posture.rawValue).\(orientation)"
    }

    func setLayout(_ l: SessionLayout) {
        withAnimation(.snappy) { layout = l }
        UserDefaults.standard.set(l.rawValue, forKey: layoutKey)
        if l == .laptop { setKeyboard(visible: false) }
    }

    // MARK: Stream

    /// The stream is a fixed size (Sunshine scales the PC's screen to it), so layout
    /// changes only refit the picture; the first layout pass starts the connection.
    private func desktopAreaChanged(_ size: CGSize) {
        guard !started, size.width > 0, size.height > 0 else { return }
        started = true
        session.connect()
    }

    // MARK: Keyboard

    func toggleKeyboard() { setKeyboard(visible: !keyboardVisible) }

    func setKeyboard(visible: Bool) {
        keyboardVisible = visible
        desktopView.softwareKeyboardVisible = visible
        desktopView.becomeFirstResponderIfNeeded()
    }

    // MARK: Lifecycle

    private func phaseChanged(_ phase: StreamSession.Phase) {
        switch phase {
        case .connected:
            store?.markConnected(connection.id)
            connectedAt = Date()
            endAutoReconnect()
            autoWakeUsed = false
            wakeGaveUp = false
            startInbox()
            noteBatteryEaseOffIfNeeded()
            directTouchSupportKnown()
            desktopView.becomeFirstResponderIfNeeded()
            desktopView.updateCursorLayer()
        case .failed:
            saveThumbnail()
            poorTimer?.invalidate()
            stopInbox()
            dictation.stop()
            let wasRunning = connectedAt != nil
            connectedAt = nil
            // Already rejoining after a drop: this attempt failed, so back off and try again
            // (scheduleReconnect gives up once the Settings timeout passes and shows the card).
            if reconnecting {
                scheduleReconnect()
                break
            }
            // A first attempt that couldn't reach a computer with a saved MAC address: it may be
            // asleep, so send the wake signal and keep trying behind the "Waking…" card. Once per
            // successful connection, so "Try again" after a wake that didn't work is a plain retry.
            if !wasRunning, !userDisconnected, !autoWakeUsed, wakeBeforeConnectEnabled,
               session.lastFailureWasUnreachable, sendWakePacket() {
                autoWakeUsed = true
                waking = true
                scheduleReconnect()
                break
            }
            // A running stream that died on a struggling network: retry lower, automatically.
            let recentlyPoor = lastPoorAt.map { Date().timeIntervalSince($0) < 20 } ?? false
            if wasRunning, !userDisconnected {
                if recentlyPoor || session.lastTermination == StreamSession.videoStalled {
                    stepDown(reconnectNow: true)
                } else if autoReconnectEnabled {
                    // Any other unexpected drop: rejoin the same desktop with growing backoff.
                    scheduleReconnect()
                }
            }
        case .disconnected:
            saveThumbnail()
            poorTimer?.invalidate()
            endAutoReconnect()
            stopInbox()
            dictation.stop()
            creditSmoothSession()
        case .needsPairing:
            // A pairing problem is never auto-retried; show the pairing card instead.
            endAutoReconnect()
        default: break
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            // Stop listening first, so what was heard is typed while the stream is still up.
            dictation.stop()
            saveThumbnail()
            input.releaseHardwareKeys()
            wentToBackgroundWhileConnected = session.phase == .connected
            if wentToBackgroundWhileConnected { session.pauseForBackground() }
        case .active:
            if wentToBackgroundWhileConnected && !userDisconnected && !session.phase.isActive {
                // The stream was ended for the background; rejoin the same desktop.
                reconnect()
            }
            wentToBackgroundWhileConnected = false
        default: break
        }
    }

    func reconnect(keepingSteps: Bool = false) {
        if !keepingSteps { autoSteps = 0 }
        userDisconnected = false
        wakeGaveUp = false
        started = true
        desktopView.resetZoom()
        session.connect()
    }

    func disconnect() {
        userDisconnected = true
        endAutoReconnect()
        dictation.stop()
        saveThumbnail()
        session.disconnect()
    }

    // MARK: Auto-reconnect after a drop

    /// Rejoin the same desktop automatically after an unexpected drop (on by default; set in
    /// Settings). A clean drop — not a slow network, not a pairing problem, not a disconnect you
    /// asked for — gets a few tries with growing backoff, up to `autoReconnectTimeout`, before the
    /// "Couldn't connect" card appears.
    private var autoReconnectEnabled: Bool {
        UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true
    }
    private var autoReconnectTimeout: TimeInterval {
        let saved = UserDefaults.standard.object(forKey: "autoReconnectTimeout") as? Double ?? 60
        return saved > 0 ? saved : 60
    }

    /// Wake before connecting (on by default; set in Settings). When the first attempt can't reach
    /// a computer that has a MAC address saved, Foldside sends the wake signal itself and retries
    /// every few seconds, up to `wakeConnectTimeout`, before the "Couldn't connect" card appears.
    private var wakeBeforeConnectEnabled: Bool {
        UserDefaults.standard.object(forKey: "wakeBeforeConnect") as? Bool ?? true
    }
    private var wakeConnectTimeout: TimeInterval {
        let saved = UserDefaults.standard.object(forKey: "wakeBeforeConnectTimeout") as? Double ?? 90
        return saved > 0 ? saved : 90
    }
    /// Seconds between tries while waiting for a woken computer to start.
    private static let wakeRetryInterval: TimeInterval = 5

    /// True while an automatic reconnect sequence is in progress; drives the "Reconnecting…" overlay.
    /// Also true during a wake sequence, which runs on the same timer (see `waking`).
    @Published private(set) var reconnecting = false
    /// True while the sequence in progress is waiting for a sleeping computer to wake, rather than
    /// rejoining after a drop; the card reads "Waking…" instead of "Reconnecting…".
    @Published private(set) var waking = false
    /// The wake sequence ran out of time; the "Couldn't connect" card says the signal was sent.
    @Published private(set) var wakeGaveUp = false
    private var autoWakeUsed = false
    private var reconnectAttempt = 0
    private var reconnectDeadline: Date?
    private var reconnectTimer: Timer?

    /// Schedules the next automatic reconnect attempt, with a longer backoff each time (1, 2, 4,
    /// 8, then 15 s), giving up once the next try would fall past the timeout. A wake sequence
    /// uses a steady 5 s instead, its own timeout, and re-sends the wake signal every third try.
    private func scheduleReconnect() {
        reconnectTimer?.invalidate()
        let now = Date()
        if reconnectDeadline == nil {
            reconnectDeadline = now.addingTimeInterval(waking ? wakeConnectTimeout : autoReconnectTimeout)
            reconnectAttempt = 0
        }
        reconnectAttempt += 1
        let delay = waking ? Self.wakeRetryInterval : min(Double(1 << min(reconnectAttempt - 1, 4)), 15)
        guard let deadline = reconnectDeadline, now.addingTimeInterval(delay) <= deadline else {
            let gaveUpWaking = waking
            endAutoReconnect()
            if gaveUpWaking {
                ml_log_line("Wake-on-LAN: \(connection.displayName) didn't answer in time; giving up.")
                wakeGaveUp = true
            }
            return
        }
        reconnecting = true
        if waking {
            if reconnectAttempt > 1, (reconnectAttempt - 1) % 3 == 0 { sendWakePacket() }
            ml_log_line("Waiting for \(connection.displayName) to wake (try \(reconnectAttempt))…")
        } else {
            ml_log_line("Connection dropped. Reconnecting to \(connection.displayName) (try \(reconnectAttempt))…")
        }
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.reconnecting, !self.userDisconnected else { return }
                self.reconnect(keepingSteps: false)
            }
        }
    }

    /// Ends any reconnect sequence (on success, give-up, or a user action) and hides the overlay.
    private func endAutoReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        reconnectDeadline = nil
        reconnectAttempt = 0
        if reconnecting { reconnecting = false }
        if waking { waking = false }
    }

    private func saveThumbnail() {
        if let img = session.snapshot(maxDimension: 640) { store?.saveThumbnail(img, for: connection.id) }
    }

    // MARK: Shortcuts

    func sendWindowsKey() { session.tap(Scancode.lwin) }

    func sendTaskManager() {
        session.key(Scancode.lctrl, down: true)
        session.key(Scancode.lshift, down: true)
        session.tap(Scancode.escape)
        session.key(Scancode.lshift, down: false)
        session.key(Scancode.lctrl, down: false)
    }

    func sendCombo(_ modifiers: [UInt32], _ key: UInt32) {
        for m in modifiers { session.key(m, down: true) }
        session.tap(key)
        for m in modifiers.reversed() { session.key(m, down: false) }
    }

    private var pasteTask: Task<Void, Never>?

    /// Types whatever text is on the iPhone's clipboard into the PC as Unicode — a one-way
    /// paste that needs nothing on the PC. An empty or non-text clipboard shows a notice instead.
    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showNotice("Nothing to paste — the iPhone's clipboard has no text.")
            return
        }
        // Break the text on character boundaries so a single Unicode event never overruns
        // Sunshine, and pace the chunks so a long paste doesn't flood the input queue.
        let chunks = Self.typingChunks(text)

        pasteTask?.cancel()
        pasteTask = Task { [weak self] in
            for (i, piece) in chunks.enumerated() {
                guard let self, !Task.isCancelled, self.session.phase == .connected else { return }
                self.session.type(piece)
                if i < chunks.count - 1 { try? await Task.sleep(for: .milliseconds(20)) }
            }
        }
    }

    /// Pulls the PC's clipboard text onto the iPhone's pasteboard on demand (text only, nothing
    /// is synced in the background). Needs the Foldside helper on the PC, like Focus window; an
    /// empty or non-text clipboard, or an unreachable helper, each show a notice instead.
    func getPCClipboard() {
        let host = connection.endpoint.host
        Task { [weak self] in
            do {
                let text = try await WindowHelper.fetchClipboard(host: host)
                guard let self else { return }
                guard let text, !text.isEmpty else {
                    self.showNotice("The PC's clipboard is empty or isn't text.")
                    return
                }
                UIPasteboard.general.string = text
                let oneLine = text.replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                let preview = oneLine.count > 60 ? String(oneLine.prefix(60)) + "…" : oneLine
                self.showNotice(preview.isEmpty ? "Copied the PC's clipboard to this iPhone."
                                                 : "Copied from the PC: “\(preview)”")
            } catch {
                self?.showNotice("Get PC clipboard needs the Foldside helper running on the PC.")
            }
        }
    }

    func resetZoom() { desktopView.resetZoom() }

    // MARK: Wake-on-LAN

    /// Sends a Wake-on-LAN magic packet to the saved MAC address — a UDP broadcast on the current
    /// network plus a unicast to the host — to power on a sleeping PC. Reliable on the same LAN as
    /// the PC; best-effort over Tailscale or the internet, so it may not reach a PC that's away.
    func wake() {
        guard sendWakePacket() else {
            showNotice("Add this PC's MAC address first: Edit ▸ Advanced.")
            return
        }
        showNotice("Sent a wake signal to \(connection.displayName). This may not reach a PC that's away.")
    }

    /// Sends the magic packet without any notice. Returns false when no usable MAC address is saved.
    @discardableResult
    private func sendWakePacket() -> Bool {
        let mac = connection.macAddress
        guard WakeOnLAN.parseMAC(mac) != nil else { return false }
        let host = connection.endpoint.host
        ml_log_line("Wake-on-LAN: sending magic packet to \(mac)")
        Task.detached { try? WakeOnLAN.wake(mac: mac, host: host) }
        return true
    }

    // MARK: Screenshot

    /// Grabs the current stream frame at full resolution and saves it to the phone's Photos.
    /// Asks only for add-only Photos access (least privilege); if that's declined — or the save
    /// fails — it falls back to the share sheet so the picture can still leave the app. Either
    /// way the usual notice confirms what happened.
    func saveScreenshot() {
        guard let image = session.snapshot(maxDimension: .greatestFiniteMagnitude) else {
            showNotice("No picture yet — wait for the PC's screen to appear, then try again.")
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                switch status {
                case .authorized, .limited: self.writeScreenshotToPhotos(image)
                default: self.shareScreenshot(image)
                }
            }
        }
    }

    private func writeScreenshotToPhotos(_ image: UIImage) {
        PHPhotoLibrary.shared().performChanges({
            _ = PHAssetChangeRequest.creationRequestForAsset(from: image)
        }, completionHandler: { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    self.showNotice("Screenshot saved to Photos.")
                } else {
                    ml_log_line("Screenshot: saving to Photos failed: \(error?.localizedDescription ?? "unknown")")
                    self.shareScreenshot(image)
                }
            }
        })
    }

    /// Fallback when Photos access is refused (or the save fails): hand the image to the share sheet.
    private func shareScreenshot(_ image: UIImage) {
        guard let presenter = topViewController() else {
            showNotice("Couldn't save the screenshot. Allow Photos access in Settings to keep it.")
            return
        }
        let share = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        // On iPad the share sheet is a popover and traps without a source anchor.
        if let popover = share.popoverPresentationController {
            popover.sourceView = desktopView
            popover.sourceRect = CGRect(x: desktopView.bounds.midX, y: desktopView.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        presenter.present(share, animated: true)
    }

    private func topViewController() -> UIViewController? {
        var top = desktopView.window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    // MARK: Files from the PC

    private var inboxPoll: Timer?
    private var inboxBusy = false
    private var inboxQuietUntil = Date.distantPast

    /// While connected, picks up files sent with Explorer's "Send to > Foldside (iPhone)".
    private func startInbox() {
        inboxPoll?.invalidate()
        inboxPoll = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkInbox() }
        }
        checkInbox()
    }

    private func stopInbox() {
        inboxPoll?.invalidate()
        inboxPoll = nil
    }

    private func checkInbox() {
        guard !inboxBusy, session.phase == .connected, Date() >= inboxQuietUntil else { return }
        inboxBusy = true
        let host = connection.endpoint.host
        Task { [weak self] in
            // No helper on the PC (or an older one) is normal: just look again later.
            let items = (try? await FileInbox.pending(host: host)) ?? []
            for item in items {
                self?.showNotice("Receiving “\(item.name)” from the PC…")
                do {
                    let saved = try await FileInbox.receive(item, host: host)
                    ml_log_line("Files: received \(saved.lastPathComponent) (\(item.size) bytes)")
                    self?.showNotice("Received “\(saved.lastPathComponent)”. It's in the Files app: On My iPhone › Foldside.")
                } catch {
                    ml_log_line("Files: receiving \(item.name) failed: \(error.localizedDescription)")
                    self?.showNotice("Couldn't receive “\(item.name)”. Foldside will try again shortly.")
                    self?.inboxQuietUntil = Date().addingTimeInterval(30)
                    break
                }
            }
            self?.inboxBusy = false
        }
    }

    // MARK: Window focus

    private func windowFocusChanged() {
        UserDefaults.standard.set(windowFocus, forKey: "windowFocus")
        focusPoll?.invalidate()
        focusPoll = nil
        if windowFocus {
            showNotice("Tap a window to zoom to it. Tap outside it to see the whole desktop.")
            focusPoll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pollFocus() }
            }
        } else {
            focusTask?.cancel()
            desktopView.setFocus(nil)
        }
    }

    private func clicked(at remote: CGPoint) {
        guard windowFocus else { return }
        focusTask?.cancel()
        focusTask = Task { [weak self] in
            // Give the click a moment to bring the window to the front.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await self?.focusWindow(at: remote, animateIfSame: false)
        }
    }

    /// Follows the focused window as it moves, resizes or closes.
    private func pollFocus() {
        guard windowFocus, !pollInFlight, session.phase == .connected, let r = desktopView.focusRect else { return }
        pollInFlight = true
        Task { [weak self] in
            await self?.focusWindow(at: CGPoint(x: r.midX, y: r.midY), animateIfSame: false)
            self?.pollInFlight = false
        }
    }

    private func focusWindow(at remote: CGPoint, animateIfSame: Bool) async {
        let size = remoteResolution
        guard size.width > 0 else { return }
        do {
            let rect = try await WindowHelper.window(at: remote, streamSize: size, host: connection.endpoint.host)
            guard windowFocus, !Task.isCancelled else { return }
            if let rect {
                if let current = desktopView.focusRect, Self.close(current, rect), !animateIfSame { return }
                desktopView.setFocus(rect)
            } else if desktopView.focusRect != nil {
                desktopView.setFocus(nil)
            }
        } catch {
            guard windowFocus, !Task.isCancelled else { return }
            windowFocus = false
            showNotice("Window focus needs the Foldside helper running on the PC.")
        }
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 3 && abs(a.minY - b.minY) < 3 && abs(a.width - b.width) < 3 && abs(a.height - b.height) < 3
    }

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}
