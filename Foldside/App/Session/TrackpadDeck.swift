import SwiftUI
import UIKit

/// Bottom half of Laptop layout: a laptop-style trackpad with click buttons and
/// the PC key strip. Works regardless of the desktop's input mode.
struct TrackpadDeck: View {
    @ObservedObject var controller: SessionController

    var body: some View {
        VStack(spacing: 10) {
            KeyStripRepresentable(input: controller.input)
                .frame(height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            TrackpadSurfaceRepresentable(controller: controller)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(white: 0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                        )
                )
                .overlay(alignment: .center) {
                    Text("Trackpad")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white.opacity(0.18))
                        .allowsHitTesting(false)
                }

            HStack(spacing: 10) {
                ClickButton(label: "Left") { down in controller.clickButton(.left, down: down) }
                ClickButton(label: "Right") { down in controller.clickButton(.right, down: down) }
                    .frame(maxWidth: 140)
                Button {
                    controller.toggleKeyboard()
                } label: {
                    Image(systemName: controller.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.title3)
                        .frame(width: 56, height: 48)
                        .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .foregroundStyle(.white)
                .accessibilityLabel("Keyboard")
            }
            .frame(height: 48)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Color(white: 0.09))
    }
}

/// A press-and-hold capable mouse button (hold Left + move on the trackpad = drag).
private struct ClickButton: View {
    let label: String
    let action: (Bool) -> Void
    @State private var pressed = false

    var body: some View {
        Text(label)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.85))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: pressed ? 0.32 : 0.2), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressed {
                            pressed = true
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            action(true)
                        }
                    }
                    .onEnded { _ in
                        pressed = false
                        action(false)
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(label) click")
    }
}

extension SessionController {
    func clickButton(_ button: MouseButton, down: Bool) {
        session.button(button, down: down, at: desktopView.cursorRemote)
    }
}

struct KeyStripRepresentable: UIViewRepresentable {
    let input: InputController
    func makeUIView(context: Context) -> KeyStripView { KeyStripView(input: input, showsHideButton: false) }
    func updateUIView(_ uiView: KeyStripView, context: Context) {}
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
