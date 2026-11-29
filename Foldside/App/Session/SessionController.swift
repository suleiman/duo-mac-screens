import Combine
import SwiftUI
import UIKit

/// How the device is being held. iOS has no public hinge-angle API, so on iPhone Duo
/// we infer folded vs unfolded from the screen size (see `DuoSpec`), pick a sensible
/// default layout, and remember whatever the user chooses per posture + orientation.
enum Posture: String {
    case folded    // iPhone Duo cover screen (466 × 678 pt), or any regular iPhone
    case unfolded  // iPhone Duo inner screen (626 × 890 pt) — has a hinge across the middle
    case tablet    // iPad — big screen, no hinge

    init(screenSize: CGSize, idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom) {
        if idiom == .pad {
            self = .tablet
        } else {
            self = min(screenSize.width, screenSize.height) >= DuoSpec.unfoldedMinSidePoints ? .unfolded : .folded
        }
    }

    var hasHinge: Bool { self == .unfolded }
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
    let session: RDPSession
    let input: InputController
    let desktopView: DesktopView
    private(set) lazy var keyStrip: KeyStripView = {
        let k = KeyStripView(input: input)
        k.onHideKeyboard = { [weak self] in self?.setKeyboard(visible: false) }
        return k
    }()

    @Published var inputMode: InputMode { didSet { desktopView.inputMode = inputMode } }
    @Published private(set) var layout: SessionLayout = .full
    @Published private(set) var keyboardVisible = false
    @Published private(set) var posture: Posture = .folded
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var remoteResolution: CGSize = .zero

    private weak var store: ConnectionStore?
    private var bag = Set<AnyCancellable>()
    private var started = false
    private var resizeWork: DispatchWorkItem?
    private var screenSize: CGSize = .zero
    private var wentToBackgroundWhileConnected = false
    private var userDisconnected = false

    init(connection: Connection, store: ConnectionStore) {
        self.connection = connection
        self.store = store
        session = RDPSession(connection: connection,
                             password: store.password(for: connection),
                             gatewayPassword: store.gatewayPassword(for: connection),
                             configDirectory: store.supportDirectory.appendingPathComponent("freerdp", isDirectory: true))
        inputMode = connection.defaultInputMode
        let input = InputController()
        self.input = input
        desktopView = DesktopView(input: input)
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

        session.$desktopSize
            .sink { [weak self] size in
                self?.desktopView.setDesktopSize(size)
                self?.remoteResolution = size
            }
            .store(in: &bag)
        session.$cursor
            .sink { [weak self] _ in DispatchQueue.main.async { self?.desktopView.updateCursorLayer() } }
            .store(in: &bag)
        session.$phase
            .sink { [weak self] phase in self?.phaseChanged(phase) }
            .store(in: &bag)
    }

    // MARK: Screen / posture

    /// Called with the full window size (not just the desktop area).
    func screenChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != screenSize else { return }
        screenSize = size
        let newPosture = Posture(screenSize: size)
        posture = newPosture
        let remembered = UserDefaults.standard.string(forKey: layoutKey).flatMap(SessionLayout.init(rawValue:))
        withAnimation(.snappy) { layout = remembered ?? defaultLayout }
    }

    /// Open + portrait puts the Duo's fold horizontally across the middle: that's how you
    /// hold it half-closed like a laptop, so start there. Everything else starts full screen.
    private var defaultLayout: SessionLayout {
        posture == .unfolded && screenSize.height > screenSize.width ? .laptop : .full
    }

    /// Height of the trackpad deck in Laptop layout. On an unfolded Duo the split sits
    /// exactly on the hinge so nothing important is drawn across the fold.
    func deckHeight(for size: CGSize) -> CGFloat {
        if posture.hasHinge, DuoSpec.hinge(in: size).axis == .horizontal {
            return size.height - DuoSpec.hinge(in: size).position
        }
        return max(220, size.height * 0.46)
    }

    private var layoutKey: String {
        let orientation = screenSize.width > screenSize.height ? "landscape" : "portrait"
        return "layout.\(posture.rawValue).\(orientation)"
    }

    func setLayout(_ l: SessionLayout) {
        withAnimation(.snappy) { layout = l }
        UserDefaults.standard.set(l.rawValue, forKey: layoutKey)
        if l == .laptop { setKeyboard(visible: false) }
    }

    // MARK: Resolution

    private func desktopAreaChanged(_ size: CGSize) {
        if !started {
            started = true
            let (px, scale) = remoteGeometry(for: size)
            session.connect(pixelSize: px, scalePercent: scale)
            return
        }
        guard connection.resolution == .matchScreen, session.phase == .connected else { return }
        // Folding/unfolding fires several layout passes; wait for it to settle.
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let (px, scale) = self.remoteGeometry(for: size)
            self.session.requestResize(pixelSize: px, scalePercent: scale)
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Remote pixel size + Windows scale (%) for a desktop area in points.
    func remoteGeometry(for points: CGSize) -> (CGSize, Int) {
        let textScale = CGFloat(connection.textSize) / 100
        switch connection.resolution {
        case let .fixed(w, h):
            return (CGSize(width: w, height: h), roundScale(100 * textScale))
        case .matchScreen:
            let screenScale = desktopView.window?.screen.scale ?? desktopView.traitCollection.displayScale
            var k: CGFloat
            switch connection.sharpness {
            case .fast: k = 1
            case .balanced: k = min(2, screenScale)
            case .retina: k = screenScale
            }
            // Stay within what Windows and the link can comfortably handle.
            let maxSide: CGFloat = 3840, maxArea: CGFloat = 3840 * 2400
            while k > 1, max(points.width, points.height) * k > maxSide || points.width * points.height * k * k > maxArea {
                k -= 0.25
            }
            var w = (points.width * k).rounded(.down), h = (points.height * k).rounded(.down)
            w -= w.truncatingRemainder(dividingBy: 2)
            w = max(w, 640); h = max(h, 480)
            // On a phone screen, 1× text would be microscopic; match iOS's physical text size.
            let scale = roundScale(k * 100 * textScale)
            return (CGSize(width: w, height: h), scale)
        }
    }

    private func roundScale(_ s: CGFloat) -> Int {
        let steps = [100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500]
        return steps.min(by: { abs(CGFloat($0) - s) < abs(CGFloat($1) - s) }) ?? 100
    }

    // MARK: Keyboard

    func toggleKeyboard() { setKeyboard(visible: !keyboardVisible) }

    func setKeyboard(visible: Bool) {
        keyboardVisible = visible
        desktopView.softwareKeyboardVisible = visible
        desktopView.becomeFirstResponderIfNeeded()
    }

    // MARK: Lifecycle

    private func phaseChanged(_ phase: RDPSession.Phase) {
        switch phase {
        case .connected:
            store?.markConnected(connection.id)
            desktopView.becomeFirstResponderIfNeeded()
        case .disconnected, .failed:
            saveThumbnail()
        default: break
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            saveThumbnail()
            input.releaseHardwareKeys()
            wentToBackgroundWhileConnected = session.phase == .connected
            session.setSuppressOutput(true)
        case .active:
            if session.phase == .connected {
                session.setSuppressOutput(false)
            } else if wentToBackgroundWhileConnected && !userDisconnected {
                // iOS dropped the socket while we were away — pick up where we left off.
                reconnect()
            }
            wentToBackgroundWhileConnected = false
        default: break
        }
    }

    func reconnect() {
        userDisconnected = false
        let size = desktopView.bounds.size
        let (px, scale) = remoteGeometry(for: size == .zero ? CGSize(width: 1024, height: 768) : size)
        desktopView.resetZoom()
        session.connect(pixelSize: px, scalePercent: scale)
    }

    func disconnect() {
        userDisconnected = true
        saveThumbnail()
        session.disconnect()
    }

    private func saveThumbnail() {
        if let img = session.snapshot() { store?.saveThumbnail(img, for: connection.id) }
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

    func resetZoom() { desktopView.resetZoom() }
}
