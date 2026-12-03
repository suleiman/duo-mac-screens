import SwiftUI
import UIKit

extension SessionController {
    func clickButton(_ button: MouseButton, down: Bool) {
        session.button(button, down: down, at: desktopView.cursorRemote)
    }
}

struct TrackpadSurfaceRepresentable: UIViewRepresentable {
    let controller: SessionController
    func makeUIView(context: Context) -> TrackpadSurfaceView { TrackpadSurfaceView(controller: controller) }
    func updateUIView(_ uiView: TrackpadSurfaceView, context: Context) {}
}

/// Relative pointer surface that behaves like a laptop touchpad:
///
/// - 1 finger moves the pointer; tap = left click; tap then touch-and-slide drags;
///   press and hold, then slide, also drags.
/// - 2 fingers scroll (with momentum when you flick); tap = right click; pinch = zoom (Ctrl + wheel).
/// - 3 fingers: tap = middle click; swipe up = Task View, down = show the desktop,
///   left or right = switch to the previous app.
///
/// It reads raw touches instead of stacking gesture recognizers: fingers never land at exactly
/// the same moment, and a one-finger pan recognizer would claim the first finger of every
/// two-finger scroll before the second one arrived.
@MainActor
final class TrackpadSurfaceView: UIView {
    private unowned let controller: SessionController

    private enum Mode { case idle, pointer, scroll, pinch, swipe, swiped }

    private var points: [ObjectIdentifier: CGPoint] = [:]
    private var mode: Mode = .idle
    private var maxFingers = 0
    private var gestureStart: CFTimeInterval = 0
    private var moved = false
    private var startCentroid: CGPoint = .zero
    private var lastCentroid: CGPoint = .zero
    private var startSpread: CGFloat = 0
    private var lastSpread: CGFloat = 0
    private var lastMoveTime: CFTimeInterval = 0
    private var velocity: CGPoint = .zero          // points per second, smoothed

    private var dragging = false
    private var holdTimer: Timer?
    private var lastTap: (time: CFTimeInterval, point: CGPoint)?
    private var tapThenDrag = false
    private var pinchRemainder: CGFloat = 0

    private var momentumLink: CADisplayLink?
    private var momentumVelocity: CGPoint = .zero
    private var momentumLast: CFTimeInterval = 0

    private let slop: CGFloat = 8
    private let tapMaxDuration: CFTimeInterval = 0.28

    init(controller: SessionController) {
        self.controller = controller
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopMomentum()
        let wasEmpty = points.isEmpty
        for t in touches { points[ObjectIdentifier(t)] = t.location(in: self) }
        let now = CACurrentMediaTime()
        if wasEmpty {
            mode = .idle
            moved = false
            maxFingers = 0
            gestureStart = now
            velocity = .zero
            lastMoveTime = now
            // A second touch right after a tap, in about the same place, drags.
            if let tap = lastTap, now - tap.time < 0.3, let p = touches.first?.location(in: self),
               hypot(p.x - tap.point.x, p.y - tap.point.y) < 44 {
                tapThenDrag = true
            }
            startHoldTimer()
        }
        maxFingers = max(maxFingers, points.count)
        if points.count > 1 { holdTimer?.invalidate() }
        rebaseline()
        startCentroid = lastCentroid
        startSpread = lastSpread
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { points[ObjectIdentifier(t)] = t.location(in: self) }
        let c = centroid, s = spread
        let d = CGPoint(x: c.x - lastCentroid.x, y: c.y - lastCentroid.y)
        let now = CACurrentMediaTime()
        let dt = max(now - lastMoveTime, 1.0 / 240)
        lastMoveTime = now
        let instant = CGPoint(x: d.x / dt, y: d.y / dt)
        velocity = CGPoint(x: velocity.x * 0.6 + instant.x * 0.4, y: velocity.y * 0.6 + instant.y * 0.4)

        if !moved, hypot(c.x - startCentroid.x, c.y - startCentroid.y) > slop || abs(s - startSpread) > slop {
            moved = true
            if !dragging { holdTimer?.invalidate() }
        }
        defer { lastCentroid = c; lastSpread = s }
        guard moved else { return }

        switch points.count {
        case 1:
            if mode == .idle || mode == .pointer {
                mode = .pointer
                if tapThenDrag && !dragging { beginDrag() }
                controller.desktopView.moveCursorRelative(by: d, velocity: hypot(velocity.x, velocity.y))
            }
        case 2:
            if mode == .idle || mode == .pointer {
                let spreadChange = abs(s - startSpread)
                let travel = hypot(c.x - startCentroid.x, c.y - startCentroid.y)
                mode = spreadChange > 24 && spreadChange > travel * 1.3 ? .pinch : .scroll
                if mode == .pinch { beginPinch() }
            }
            if mode == .scroll {
                controller.desktopView.scroll(byPoints: d, at: controller.desktopView.cursorRemote)
            } else if mode == .pinch {
                pinch(by: s - lastSpread)
            }
        default:
            if mode == .idle || mode == .pointer || mode == .scroll { mode = .swipe }
            if mode == .swipe { swipe(total: CGPoint(x: c.x - startCentroid.x, y: c.y - startCentroid.y)) }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lifted(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lifted(touches, cancelled: true) }

    private func lifted(_ touches: Set<UITouch>, cancelled: Bool) {
        for t in touches { points.removeValue(forKey: ObjectIdentifier(t)) }
        guard points.isEmpty else {
            // Some fingers are still down: carry on from where they are, without a jump.
            rebaseline()
            return
        }
        holdTimer?.invalidate()
        let now = CACurrentMediaTime()
        let wasTap = !cancelled && !moved && !dragging && now - gestureStart < tapMaxDuration
        if dragging {
            controller.clickButton(.left, down: false)
            dragging = false
        }
        if mode == .pinch { endPinch() }
        // Fingers that stopped before lifting don't fling.
        if mode == .scroll, !cancelled, now - lastMoveTime < 0.08 { startMomentum(velocity) }
        if wasTap {
            switch maxFingers {
            case 1:
                controller.input.withModifiers { controller.session.click(.left, at: controller.desktopView.cursorRemote) }
                lastTap = (now, lastCentroid)
            case 2:
                controller.input.withModifiers { controller.session.click(.right, at: controller.desktopView.cursorRemote) }
                lastTap = nil
            default:
                controller.input.withModifiers { controller.session.click(.middle, at: controller.desktopView.cursorRemote) }
                lastTap = nil
            }
        } else {
            lastTap = nil
        }
        tapThenDrag = false
        mode = .idle
    }

    // MARK: Geometry

    private var centroid: CGPoint {
        guard !points.isEmpty else { return .zero }
        let sum = points.values.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    /// Mean distance of the fingers from their centre (0 for one finger).
    private var spread: CGFloat {
        guard points.count > 1 else { return 0 }
        let c = centroid
        return points.values.reduce(0) { $0 + hypot($1.x - c.x, $1.y - c.y) } / CGFloat(points.count)
    }

    private func rebaseline() {
        lastCentroid = centroid
        lastSpread = spread
    }

    // MARK: Drag

    private func startHoldTimer() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.points.count == 1, !self.moved, !self.dragging else { return }
                self.beginDrag()
            }
        }
    }

    private func beginDrag() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        controller.clickButton(.left, down: true)
        dragging = true
    }

    // MARK: Pinch (Ctrl + wheel, which zooms in browsers, Office, Explorer and most apps)

    private func beginPinch() {
        pinchRemainder = 0
        controller.session.key(Scancode.lctrl, down: true)
    }

    private func pinch(by delta: CGFloat) {
        pinchRemainder += delta
        let step: CGFloat = 18
        while abs(pinchRemainder) >= step {
            let dir: Int = pinchRemainder > 0 ? 1 : -1
            controller.session.scroll(dx: 0, dy: 120 * dir, at: controller.desktopView.cursorRemote)
            pinchRemainder -= step * CGFloat(dir)
        }
    }

    private func endPinch() {
        controller.session.key(Scancode.lctrl, down: false)
    }

    // MARK: Three-finger swipes

    private func swipe(total t: CGPoint) {
        guard hypot(t.x, t.y) > 44 else { return }
        mode = .swiped
        UISelectionFeedbackGenerator().selectionChanged()
        let s = controller.session
        func chord(_ mods: [UInt32], _ key: UInt32) {
            mods.forEach { s.key($0, down: true) }
            s.tap(key)
            mods.reversed().forEach { s.key($0, down: false) }
        }
        if abs(t.y) > abs(t.x) {
            if t.y < 0 { chord([Scancode.lwin], Scancode.tab) }      // up: Task View
            else { chord([Scancode.lwin], 0x20) }                     // down: show the desktop (Win+D)
        } else {
            chord([Scancode.lalt], Scancode.tab)                      // sideways: previous app
        }
    }

    // MARK: Momentum scrolling

    private func startMomentum(_ v: CGPoint) {
        guard hypot(v.x, v.y) > 250 else { return }
        momentumVelocity = v
        momentumLast = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(momentumStep))
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    @objc private func momentumStep() {
        let now = CACurrentMediaTime()
        let dt = min(now - momentumLast, 1.0 / 30)
        momentumLast = now
        let decay = CGFloat(pow(0.04, dt))   // loses ~96% of its speed per second
        momentumVelocity = CGPoint(x: momentumVelocity.x * decay, y: momentumVelocity.y * decay)
        guard hypot(momentumVelocity.x, momentumVelocity.y) > 30 else { stopMomentum(); return }
        let d = CGPoint(x: momentumVelocity.x * dt, y: momentumVelocity.y * dt)
        controller.desktopView.scroll(byPoints: d, at: controller.desktopView.cursorRemote)
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopMomentum()
            holdTimer?.invalidate()
            if dragging { controller.clickButton(.left, down: false); dragging = false }
            if mode == .pinch { endPinch() }
            points.removeAll()
            mode = .idle
        }
    }
}
