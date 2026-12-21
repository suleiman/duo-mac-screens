import UIKit

/// Subtle haptics for the on-screen keyboard: a light tap on key-down, a softer one on key-up,
/// a firmer one when a sticky modifier (Ctrl/Alt/Shift/Win/Fn) latches or locks, and a crisp
/// detent as the volume knob passes each step. It mirrors the Key sounds feature but is felt
/// rather than heard, so the keyboard still feels physical in a quiet room or on a call where
/// the silent switch has muted the sounds. On by default; independent of the silent switch and
/// of Key sounds, and turned off in the session menu.
///
/// One prepared generator per feel is reused, so fast auto-repeat typing taps the Taptic Engine
/// instead of churning out fresh generators.
@MainActor
final class Haptics {
    enum Kind {
        /// Key pressed.
        case down
        /// Key released.
        case up
        /// A sticky modifier latched or locked.
        case latch
        /// The volume knob passed a step.
        case tick
    }

    static let shared = Haptics()
    static let enabledKey = "laptop.haptics"

    var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    private let light = UIImpactFeedbackGenerator(style: .light)
    private let soft = UIImpactFeedbackGenerator(style: .soft)
    private let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private let selection = UISelectionFeedbackGenerator()

    private init() {}

    func play(_ kind: Kind) {
        guard enabled else { return }
        switch kind {
        case .down: light.impactOccurred(intensity: 0.55)
        case .up: soft.impactOccurred(intensity: 0.4)
        case .latch: rigid.impactOccurred(intensity: 0.7)
        case .tick: selection.selectionChanged()
        }
    }

    /// Readies the generators ahead of the first press so it isn't delayed.
    func prepare() {
        guard enabled else { return }
        light.prepare()
        soft.prepare()
        rigid.prepare()
        selection.prepare()
    }
}
