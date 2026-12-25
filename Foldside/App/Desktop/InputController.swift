import UIKit

/// Sticky modifier keys shared by the key strip, trackpad deck and desktop view.
/// Tap once = applies to the next key/click; tap again = locked; third tap = off.
@MainActor
final class InputController: ObservableObject {
    enum Modifier: CaseIterable, Hashable {
        case ctrl, alt, shift, win
        var scancode: UInt32 {
            switch self {
            case .ctrl: Scancode.lctrl
            case .alt: Scancode.lalt
            case .shift: Scancode.lshift
            case .win: Scancode.lwin
            }
        }
        var label: String {
            switch self {
            case .ctrl: "Ctrl"
            case .alt: "Alt"
            case .shift: "Shift"
            case .win: "Win"
            }
        }
    }

    enum Latch { case off, once, locked }

    @Published private(set) var latches: [Modifier: Latch] = [:]
    weak var session: (any RemoteSession)?

    /// Physical modifiers currently held on a hardware keyboard (so we don't double-press).
    private var heldHardware: Set<UInt32> = []

    var hasActiveModifiers: Bool { latches.values.contains { $0 != .off } }

    func latch(_ m: Modifier) -> Latch { latches[m] ?? .off }

    func cycle(_ m: Modifier) {
        switch latch(m) {
        case .off: latches[m] = .once
        case .once: latches[m] = .locked
        case .locked: latches[m] = .off
        }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func clearAll() { latches = [:] }

    /// Presses the latched modifiers around `body`, then releases one-shot latches.
    func withModifiers(_ body: () -> Void) {
        guard let session else { return }
        let active = Modifier.allCases.filter { latch($0) != .off && !heldHardware.contains($0.scancode) }
        for m in active { session.key(m.scancode, down: true) }
        body()
        for m in active.reversed() { session.key(m.scancode, down: false) }
        for m in active where latch(m) == .once { latches[m] = .off }
    }

    /// Tap a key with latched modifiers applied (key strip, software keyboard specials).
    func tap(_ scancode: UInt32) {
        withModifiers { session?.tap(scancode) }
    }

    /// A saved shortcut: its own modifiers around the key, and nothing else. Sticky latches are
    /// neither applied nor used up.
    func combo(_ modifiers: [UInt32], _ key: UInt32) {
        guard let session else { return }
        let mods = modifiers.filter { !heldHardware.contains($0) }
        for m in mods { session.key(m, down: true) }
        session.tap(key)
        for m in mods.reversed() { session.key(m, down: false) }
    }

    /// Modifiers pressed on behalf of each on-screen key that is currently down.
    private var modifiersForKey: [UInt32: [Modifier]] = [:]

    /// On-screen laptop keyboard: a key went down. Latched modifiers go down with it.
    func press(_ scancode: UInt32) {
        guard let session else { return }
        let active = Modifier.allCases.filter { latch($0) != .off && !heldHardware.contains($0.scancode) }
        for m in active { session.key(m.scancode, down: true) }
        session.key(scancode, down: true)
        modifiersForKey[scancode] = active
    }

    /// Auto-repeat while an on-screen key is held: another key-down, as a real keyboard sends.
    func repeatPress(_ scancode: UInt32) {
        session?.key(scancode, down: true)
    }

    /// On-screen laptop keyboard: the key came back up. One-shot latches are used up.
    func release(_ scancode: UInt32) {
        guard let session else { return }
        session.key(scancode, down: false)
        let active = modifiersForKey.removeValue(forKey: scancode) ?? []
        for m in active.reversed() { session.key(m.scancode, down: false) }
        for m in active where latch(m) == .once { latches[m] = .off }
    }

    /// Uses up a one-shot latch without pressing anything (a swiped word took the Shift).
    func consumeOnce(_ m: Modifier) {
        if latch(m) == .once { latches[m] = .off }
    }

    /// Text and keys sent as-is, ignoring latched modifiers (swipe typing and its corrections).
    func typeRaw(_ text: String) { session?.type(text) }
    func tapRaw(_ scancode: UInt32) { session?.tap(scancode) }

    /// Text from the software keyboard.
    func insert(_ text: String) {
        guard let session else { return }
        if hasActiveModifiers {
            // Ctrl+C and friends need scancodes, not Unicode characters.
            for ch in text {
                if let mapped = Scancode.fromCharacter(ch) {
                    let addShift = mapped.shift && latch(.shift) == .off
                    withModifiers {
                        if addShift { session.key(Scancode.lshift, down: true) }
                        session.tap(mapped.code)
                        if addShift { session.key(Scancode.lshift, down: false) }
                    }
                } else {
                    session.type(String(ch))
                }
            }
            return
        }
        for ch in text {
            switch ch {
            case "\n", "\r", "\r\n": session.tap(Scancode.enter)
            case "\t": session.tap(Scancode.tab)
            default: session.type(String(ch))
            }
        }
    }

    // Hardware keyboard bookkeeping.
    func hardwareDown(_ scancode: UInt32) {
        heldHardware.insert(scancode)
        session?.key(scancode, down: true)
    }

    func hardwareUp(_ scancode: UInt32) {
        heldHardware.remove(scancode)
        session?.key(scancode, down: false)
    }

    /// Release everything we think is held (focus loss, app backgrounded).
    func releaseHardwareKeys() {
        for sc in heldHardware { session?.key(sc, down: false) }
        heldHardware.removeAll()
    }
}
