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

/// Relative pointer surface: 1 finger moves, tap clicks, 2-finger tap right-clicks,
/// 2-finger drag scrolls, long-press-then-slide drags.
@MainActor
final class TrackpadSurfaceView: UIView, UIGestureRecognizerDelegate {
    private unowned let controller: SessionController
    private var last: CGPoint = .zero
    private var dragging = false

    init(controller: SessionController) {
        self.controller = controller
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        let move = UIPanGestureRecognizer(target: self, action: #selector(onMove(_:)))
        move.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        scroll.minimumNumberOfTouches = 2
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
        let tap2 = UITapGestureRecognizer(target: self, action: #selector(onTap2))
        tap2.numberOfTouchesRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold(_:)))
        hold.minimumPressDuration = 0.4
        hold.allowableMovement = 12
        for g in [move, scroll, tap, tap2, hold] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
        (g is UILongPressGestureRecognizer && o is UIPanGestureRecognizer)
            || (o is UILongPressGestureRecognizer && g is UIPanGestureRecognizer)
    }

    @objc private func onMove(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began: last = .zero
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - last.x, y: t.y - last.y)
            last = t
            let v = g.velocity(in: self)
            controller.desktopView.moveCursorRelative(by: d, velocity: hypot(v.x, v.y))
        case .ended, .cancelled, .failed:
            if dragging {
                controller.clickButton(.left, down: false)
                dragging = false
            }
        default: break
        }
    }

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began: last = .zero
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - last.x, y: t.y - last.y)
            last = t
            controller.desktopView.scroll(byPoints: d, at: controller.desktopView.cursorRemote)
        default: break
        }
    }

    @objc private func onTap() {
        controller.input.withModifiers { controller.session.click(.left, at: controller.desktopView.cursorRemote) }
    }

    @objc private func onTap2() {
        controller.input.withModifiers { controller.session.click(.right, at: controller.desktopView.cursorRemote) }
    }

    @objc private func onHold(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            controller.clickButton(.left, down: true)
            dragging = true
        case .ended, .cancelled:
            // If the finger never moved, the pan never started — release here.
            if dragging {
                controller.clickButton(.left, down: false)
                dragging = false
            }
        default: break
        }
    }
}
