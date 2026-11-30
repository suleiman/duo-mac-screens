import Combine
import SwiftUI
import UIKit

/// A compact 98% keyboard with a number pad and a volume knob, drawn on the bottom half
/// of the screen.
///
/// Keys send real key-down/key-up events, several keys can be held at once, and held keys
/// auto-repeat. Ctrl, Alt, Shift and Win are sticky: tap once for the next key, twice to lock,
/// a third time to release. Fn turns the arrows into Home/End/PgUp/PgDn and Backspace into
/// Delete. Turn the knob (slide up or down on it) for volume; tap it to mute.
///
/// Swipe typing: slide one finger across the letters and lift to type a whole word. The word is
/// followed by a space when the next word starts; Backspace right after removes the whole word,
/// and a strip over the function row offers the next best guesses.
@MainActor
final class LaptopKeyboardView: UIView {
    enum Action: Equatable {
        case key(UInt32)
        case modifier(InputController.Modifier)
        case fn
        case caps
        case knob
    }

    enum Style { case letter, word, blank }
    enum Tint { case normal, mint, yellow, red }

    struct KeyDef {
        var label: String = ""
        var symbol: String?
        var action: Action
        var fnLabel: String?
        var fnScancode: UInt32?
        var style: Style = .letter
        var tint: Tint = .normal
        var sound: KeySounds.Kind = .down
        var spoken: String?
        /// Position and size in key units.
        var frame: CGRect

        var isLetter: Bool {
            style == .letter && label.count == 1 && (label.first?.isLetter ?? false)
        }
    }

    /// The board is 19 key units wide and 6.2 tall (function row, a small gap, five rows).
    static let boardSize = CGSize(width: 19, height: 6.2)

    /// Height that suits a given width (keycaps a touch wider than tall).
    static func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        width / boardSize.width * boardSize.height * 0.94
    }

    var skin: Skin { didSet { if skin != oldValue { applySkin() } } }

    private unowned let input: InputController
    private var caps: [KeyCapView] = []
    private var touchCell: [ObjectIdentifier: Int] = [:]
    private var touchScancode: [ObjectIdentifier: UInt32] = [:]
    private var fnLatch: InputController.Latch = .off
    private var repeatTimer: Timer?
    private var repeatScancode: UInt32?
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private var bag = Set<AnyCancellable>()

    // Knob: one touch at a time turns it.
    private var knobTouch: ObjectIdentifier?
    private var knobStart: CGPoint = .zero
    private var knobSteps = 0
    private var knobMoved = false
    private static let knobStepPoints: CGFloat = 12

    // Swipe typing: the single letter touch that may turn into a swipe.
    private let decoder = SwipeDecoder()
    private var letterTouch: ObjectIdentifier?
    private var swipeStart: CGPoint = .zero
    private var swipePath: [CGPoint] = []
    private var swiping = false
    private var letterHeld = false
    private var holdTimer: Timer?
    private let trail = CAShapeLayer()
    private var unitWidth: CGFloat = 30
    /// What the last swipe typed (with its leading space), for Backspace and corrections.
    private var lastSwipeText: String?
    private var pendingSpace = false
    private var casing: (String) -> String = { $0 }
    private let candidateView = UIView()
    private var candidateButtons: [UIButton] = []
    private var candidateTimer: Timer?

    init(input: InputController, skin: Skin) {
        self.input = input
        self.skin = skin
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1

        for def in Self.keys {
            let cap = KeyCapView(def: def)
            cap.isUserInteractionEnabled = false
            addSubview(cap)
            caps.append(cap)
        }
        trail.fillColor = nil
        trail.lineCap = .round
        trail.lineJoin = .round
        trail.zPosition = 20
        trail.isHidden = true
        layer.addSublayer(trail)
        candidateView.isHidden = true
        candidateView.layer.cornerRadius = 8
        candidateView.layer.cornerCurve = .continuous
        candidateView.layer.zPosition = 21
        addSubview(candidateView)
        applySkin()
        input.$latches
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshLatches() }
            .store(in: &bag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let pad = max(5, bounds.width * 0.014)
        let area = bounds.insetBy(dx: pad, dy: pad)
        guard area.width > 0, area.height > 0 else { return }
        let gap = max(2.5, area.width * 0.0055)
        let unitW = (area.width + gap) / Self.boardSize.width
        let unitH = (area.height + gap) / Self.boardSize.height
        var centers: [Character: CGPoint] = [:]
        for cap in caps {
            let f = cap.def.frame
            cap.frame = CGRect(x: area.minX + f.minX * unitW, y: area.minY + f.minY * unitH,
                               width: f.width * unitW - gap, height: f.height * unitH - gap)
            cap.unitHeight = unitH - gap
            if cap.def.isLetter, let c = cap.def.label.lowercased().first {
                centers[c] = CGPoint(x: cap.frame.midX, y: cap.frame.midY)
            }
        }
        unitWidth = unitW
        decoder.centers = centers
        decoder.keyWidth = unitW
        trail.lineWidth = max(4, unitH * 0.16)
        // Suggestions cover the function row while they are showing.
        candidateView.frame = CGRect(x: area.minX, y: area.minY, width: area.width, height: unitH - gap)
        layoutCandidates()
    }

    // MARK: Look

    private func applySkin() {
        let p = skin.palette
        backgroundColor = p.well
        layer.borderColor = p.caseEdge.cgColor
        trail.strokeColor = p.latched.withAlphaComponent(0.75).cgColor
        candidateView.backgroundColor = p.keySide
        for b in candidateButtons { styleCandidate(b) }
        for cap in caps { cap.apply(p) }
        refreshLatches()
    }

    private func refreshLatches() {
        for cap in caps {
            switch cap.def.action {
            case let .modifier(m): cap.setLatch(input.latch(m))
            case .fn: cap.setLatch(fnLatch)
            default: break
            }
            cap.showFnLegend(fnLatch != .off && cap.def.fnLabel != nil)
        }
    }

    // MARK: Touches

    private func cellIndex(at point: CGPoint) -> Int? {
        var best: (Int, CGFloat)?
        for (i, cap) in caps.enumerated() {
            let f = cap.frame
            if f.insetBy(dx: -2, dy: -2).contains(point) { return i }
            let dx = max(f.minX - point.x, 0, point.x - f.maxX)
            let dy = max(f.minY - point.y, 0, point.y - f.maxY)
            let d = hypot(dx, dy)
            if d < 10, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let i = cellIndex(at: touch.location(in: self)) else { continue }
            let id = ObjectIdentifier(touch)
            let def = caps[i].def
            if def.action == .knob {
                guard knobTouch == nil else { continue }
                knobTouch = id
                knobStart = touch.location(in: self)
                knobSteps = 0
                knobMoved = false
                touchCell[id] = i
                caps[i].setPressed(true)
                continue
            }
            if def.isLetter, letterTouch == nil, swipeAllowed {
                // Wait to see whether this becomes a swipe, a tap or a hold.
                letterTouch = id
                swipeStart = touch.location(in: self)
                swipePath = [swipeStart]
                swiping = false
                letterHeld = false
                touchCell[id] = i
                haptic.impactOccurred(intensity: 0.5)
                KeySounds.shared.play(def.sound)
                caps[i].setPressed(true)
                holdTimer?.invalidate()
                holdTimer = Timer.scheduledTimer(timeInterval: 0.42, target: self, selector: #selector(letterHoldFired),
                                                 userInfo: nil, repeats: false)
                continue
            }
            touchCell[id] = i
            haptic.impactOccurred(intensity: 0.5)
            KeySounds.shared.play(def.sound)
            caps[i].setPressed(true)
            if case let .key(sc) = def.action, sc == Scancode.backspace, fnLatch == .off, let last = lastSwipeText {
                // Backspace right after a swipe removes the whole word.
                for _ in 0..<last.count { input.tapRaw(Scancode.backspace) }
                endSwipeContext()
                continue
            }
            if !def.isLetter { endSwipeContext() }
            switch def.action {
            case let .modifier(m):
                input.cycle(m)
            case .fn:
                fnLatch = fnLatch == .off ? .once : (fnLatch == .once ? .locked : .off)
                refreshLatches()
            case .caps:
                input.press(Scancode.capsLock)
                input.release(Scancode.capsLock)
            case let .key(sc):
                let code = (fnLatch != .off ? def.fnScancode : nil) ?? sc
                touchScancode[id] = code
                input.press(code)
                startRepeat(code)
            case .knob:
                break
            }
        }
        haptic.prepare()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Keys stay pressed until the finger lifts, like a real keyboard. A letter touch can turn
        // into a swipe, and the knob turns.
        if let id = letterTouch, let touch = touches.first(where: { ObjectIdentifier($0) == id }) {
            trackSwipe(touch, event: event)
        }
        guard let knobID = knobTouch, let touch = touches.first(where: { ObjectIdentifier($0) == knobID }),
              let i = touchCell[knobID] else { return }
        let p = touch.location(in: self)
        let travel = (knobStart.y - p.y) + (p.x - knobStart.x) * 0.5   // up or right turns it up
        if abs(travel) > 6 { knobMoved = true }
        let steps = Int((travel / Self.knobStepPoints).rounded(.towardZero))
        while knobSteps != steps {
            let up = steps > knobSteps
            knobSteps += up ? 1 : -1
            let code = up ? Scancode.volumeUp : Scancode.volumeDown
            input.press(code)
            input.release(code)
            caps[i].knobAngle += up ? 0.42 : -0.42
            KeySounds.shared.play(.tick)
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, cancelled: true) }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard let i = touchCell.removeValue(forKey: id) else { continue }
            if !touchCell.values.contains(i) { caps[i].setPressed(false) }
            if id == letterTouch {
                finishLetter(id: id, cell: i, cancelled: cancelled)
                continue
            }
            if id == knobTouch {
                knobTouch = nil
                if !knobMoved && !cancelled {
                    KeySounds.shared.play(.down)
                    input.press(Scancode.volumeMute)
                    input.release(Scancode.volumeMute)
                }
                continue
            }
            KeySounds.shared.play(caps[i].def.sound == .space ? .spaceUp : .up)
            if let code = touchScancode.removeValue(forKey: id) {
                if repeatScancode == code { stopRepeat() }
                input.release(code)
                if fnLatch == .once, caps[i].def.fnScancode != nil {
                    fnLatch = .off
                    refreshLatches()
                }
            }
        }
    }

    // MARK: Swipe typing

    private var swipeAllowed: Bool {
        fnLatch == .off && input.latch(.ctrl) == .off && input.latch(.alt) == .off && input.latch(.win) == .off
    }

    private func trackSwipe(_ touch: UITouch, event: UIEvent?) {
        guard !letterHeld, let id = letterTouch, let startCell = touchCell[id] else { return }
        for t in event?.coalescedTouches(for: touch) ?? [touch] { swipePath.append(t.location(in: self)) }
        let p = touch.location(in: self)
        if !swiping {
            guard hypot(p.x - swipeStart.x, p.y - swipeStart.y) > unitWidth * 0.6,
                  let j = cellIndex(at: p), j != startCell, caps[j].def.isLetter else { return }
            swiping = true
            holdTimer?.invalidate()
            caps[startCell].setPressed(false)
            hideCandidates()
            trail.removeAllAnimations()
            trail.opacity = 1
            trail.isHidden = false
        }
        let path = UIBezierPath()
        path.move(to: swipePath[0])
        for q in swipePath.dropFirst() { path.addLine(to: q) }
        trail.path = path.cgPath
    }

    @objc private func letterHoldFired() {
        // Held without moving: behave like a held key (press now, auto-repeat).
        guard let id = letterTouch, !swiping, let i = touchCell[id], case let .key(sc) = caps[i].def.action else { return }
        letterHeld = true
        commitPendingSpace()
        endSwipeContext()
        touchScancode[id] = sc
        input.press(sc)
        startRepeat(sc)
    }

    private func finishLetter(id: ObjectIdentifier, cell i: Int, cancelled: Bool) {
        letterTouch = nil
        holdTimer?.invalidate()
        if swiping {
            swiping = false
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0
            a.duration = 0.3
            trail.opacity = 0
            trail.add(a, forKey: "fade")
            if !cancelled { commitSwipe(swipePath) }
            return
        }
        if !touchCell.values.contains(i) { caps[i].setPressed(false) }
        KeySounds.shared.play(.up)
        if letterHeld {
            letterHeld = false
            if let code = touchScancode.removeValue(forKey: id) {
                if repeatScancode == code { stopRepeat() }
                input.release(code)
            }
        } else if !cancelled, case let .key(sc) = caps[i].def.action {
            commitPendingSpace()
            endSwipeContext()
            input.press(sc)
            input.release(sc)
        }
    }

    private func commitPendingSpace() {
        if pendingSpace { input.typeRaw(" ") }
        pendingSpace = false
    }

    /// Anything other than a swipe ends the "last swiped word" context.
    private func endSwipeContext() {
        lastSwipeText = nil
        pendingSpace = false
        hideCandidates()
    }

    private func commitSwipe(_ path: [CGPoint]) {
        let words = decoder.decode(path)
        guard let best = words.first else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        switch input.latch(.shift) {
        case .once:
            casing = { $0.prefix(1).uppercased() + $0.dropFirst() }
            input.consumeOnce(.shift)
        case .locked:
            casing = { $0.uppercased() }
        case .off:
            casing = { $0 }
        }
        let text = (pendingSpace ? " " : "") + casing(best)
        input.typeRaw(text)
        lastSwipeText = text
        pendingSpace = true
        showCandidates(words.map(casing), chosen: casing(best))
    }

    private func showCandidates(_ words: [String], chosen: String) {
        for b in candidateButtons { b.removeFromSuperview() }
        candidateButtons = words.prefix(4).map { w in
            let b = UIButton(type: .custom)
            b.setTitle(w, for: .normal)
            b.isSelected = w == chosen
            b.addTarget(self, action: #selector(candidateTapped(_:)), for: .touchUpInside)
            styleCandidate(b)
            candidateView.addSubview(b)
            return b
        }
        layoutCandidates()
        candidateView.isHidden = words.count < 2
        candidateTimer?.invalidate()
        candidateTimer = Timer.scheduledTimer(timeInterval: 6, target: self, selector: #selector(hideCandidatesTimer),
                                              userInfo: nil, repeats: false)
    }

    private func styleCandidate(_ b: UIButton) {
        let p = skin.palette
        b.setTitleColor(p.legend, for: .normal)
        b.setTitleColor(p.latched, for: .selected)
        b.titleLabel?.font = .systemFont(ofSize: 14, weight: b.isSelected ? .semibold : .regular)
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.titleLabel?.minimumScaleFactor = 0.6
    }

    private func layoutCandidates() {
        guard !candidateButtons.isEmpty else { return }
        let w = candidateView.bounds.width / CGFloat(candidateButtons.count)
        for (i, b) in candidateButtons.enumerated() {
            b.frame = CGRect(x: CGFloat(i) * w, y: 0, width: w, height: candidateView.bounds.height)
        }
    }

    @objc private func candidateTapped(_ sender: UIButton) {
        guard let word = sender.title(for: .normal), let last = lastSwipeText else { return }
        let lead = last.hasPrefix(" ") ? " " : ""
        for _ in 0..<last.count { input.tapRaw(Scancode.backspace) }
        let text = lead + word
        input.typeRaw(text)
        lastSwipeText = text
        KeySounds.shared.play(.down)
        for b in candidateButtons {
            b.isSelected = b === sender
            styleCandidate(b)
        }
    }

    @objc private func hideCandidatesTimer() { hideCandidates() }

    private func hideCandidates() {
        candidateTimer?.invalidate()
        candidateView.isHidden = true
    }

    // MARK: Auto-repeat

    private func startRepeat(_ code: UInt32) {
        stopRepeat()
        repeatScancode = code
        repeatTimer = Timer.scheduledTimer(timeInterval: 0.42, target: self, selector: #selector(beginRepeating),
                                           userInfo: nil, repeats: false)
    }

    @objc private func beginRepeating() {
        guard repeatScancode != nil else { return }
        repeatTimer = Timer.scheduledTimer(timeInterval: 0.05, target: self, selector: #selector(repeatTick),
                                           userInfo: nil, repeats: true)
    }

    @objc private func repeatTick() {
        guard let code = repeatScancode else { stopRepeat(); return }
        input.repeatPress(code)
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatScancode = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopRepeat()
            for code in touchScancode.values { input.release(code) }
            touchScancode.removeAll()
            touchCell.removeAll()
            knobTouch = nil
            letterTouch = nil
            swiping = false
            letterHeld = false
            holdTimer?.invalidate()
            trail.isHidden = true
            endSwipeContext()
        }
    }

    // MARK: Key map (US layout)

    static let keys: [KeyDef] = {
        var k: [KeyDef] = []
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 1, _ h: CGFloat = 1) -> CGRect {
            CGRect(x: x, y: y, width: w, height: h)
        }
        func key(_ label: String, _ sc: UInt32, _ frame: CGRect) {
            k.append(KeyDef(label: label, action: .key(sc), frame: frame))
        }
        func word(_ label: String, _ action: Action, _ frame: CGRect, fn: (String, UInt32)? = nil,
                  sound: KeySounds.Kind = .down) {
            k.append(KeyDef(label: label, action: action, fnLabel: fn?.0, fnScancode: fn?.1,
                            style: .word, sound: sound, frame: frame))
        }
        func icon(_ symbol: String, _ sc: UInt32, _ spoken: String, _ frame: CGRect, fn: (String, UInt32)? = nil) {
            k.append(KeyDef(symbol: symbol, action: .key(sc), fnLabel: fn?.0, fnScancode: fn?.1,
                            style: .word, spoken: spoken, frame: frame))
        }
        func blank(_ tint: Tint, _ sc: UInt32, _ spoken: String, _ frame: CGRect) {
            k.append(KeyDef(action: .key(sc), style: .blank, tint: tint, spoken: spoken, frame: frame))
        }

        // Function row: Esc, F1–F9 in groups, mute and volume, the knob, Home, End, two accent keys.
        blank(.mint, Scancode.escape, "escape", r(0, 0))
        for n in 1...4 { word("F\(n)", .key(Scancode.function(n)), r(0.25 + CGFloat(n), 0)) }
        for n in 5...8 { word("F\(n)", .key(Scancode.function(n)), r(0.5 + CGFloat(n), 0)) }
        word("F9", .key(Scancode.function(9)), r(9.75, 0))
        icon("speaker.slash.fill", Scancode.volumeMute, "mute", r(10.75, 0))
        icon("speaker.wave.1.fill", Scancode.volumeDown, "volume down", r(11.75, 0))
        icon("speaker.wave.3.fill", Scancode.volumeUp, "volume up", r(12.75, 0))
        k.append(KeyDef(action: .knob, style: .blank, spoken: "volume knob", frame: r(14, 0)))
        word("HOME", .key(Scancode.home), r(15, 0))
        word("END", .key(Scancode.end), r(16, 0))
        blank(.yellow, Scancode.printScreen, "print screen", r(17, 0))
        blank(.red, Scancode.delete, "delete", r(18, 0))

        // Number row
        let y1: CGFloat = 1.2
        let numbers: [(String, UInt32)] = [("` ~", 0x29), ("1 !", 0x02), ("2 @", 0x03), ("3 #", 0x04), ("4 $", 0x05),
                                           ("5 %", 0x06), ("6 ^", 0x07), ("7 &", 0x08), ("8 *", 0x09), ("9 (", 0x0A),
                                           ("0 )", 0x0B), ("- _", 0x0C), ("= +", 0x0D)]
        for (i, n) in numbers.enumerated() { key(n.0, n.1, r(CGFloat(i), y1)) }
        word("BACKSPACE", .key(Scancode.backspace), r(13, y1, 2), fn: ("DELETE", Scancode.delete), sound: .big)
        word("NUM", .key(Scancode.numLock), r(15, y1))
        key("/", 0x135, r(16, y1)); key("*", 0x37, r(17, y1)); key("-", 0x4A, r(18, y1))

        // Top letter row
        let y2: CGFloat = 2.2
        word("TAB", .key(Scancode.tab), r(0, y2, 1.5))
        let q: [(String, UInt32)] = [("Q", 0x10), ("W", 0x11), ("E", 0x12), ("R", 0x13), ("T", 0x14),
                                     ("Y", 0x15), ("U", 0x16), ("I", 0x17), ("O", 0x18), ("P", 0x19),
                                     ("[ {", 0x1A), ("] }", 0x1B)]
        for (i, c) in q.enumerated() { key(c.0, c.1, r(1.5 + CGFloat(i), y2)) }
        key("\\ |", 0x2B, r(13.5, y2, 1.5))
        key("7", 0x47, r(15, y2)); key("8", 0x48, r(16, y2)); key("9", 0x49, r(17, y2))
        key("+", 0x4E, r(18, y2, 1, 2))

        // Home row
        let y3: CGFloat = 3.2
        word("CAPS", .caps, r(0, y3, 1.75))
        let a: [(String, UInt32)] = [("A", 0x1E), ("S", 0x1F), ("D", 0x20), ("F", 0x21), ("G", 0x22),
                                     ("H", 0x23), ("J", 0x24), ("K", 0x25), ("L", 0x26), ("; :", 0x27), ("' \"", 0x28)]
        for (i, c) in a.enumerated() { key(c.0, c.1, r(1.75 + CGFloat(i), y3)) }
        word("ENTER", .key(Scancode.enter), r(12.75, y3, 2.25), sound: .big)
        key("4", 0x4B, r(15, y3)); key("5", 0x4C, r(16, y3)); key("6", 0x4D, r(17, y3))

        // Bottom letter row
        let y4: CGFloat = 4.2
        word("SHIFT", .modifier(.shift), r(0, y4, 2.25), sound: .big)
        let z: [(String, UInt32)] = [("Z", 0x2C), ("X", 0x2D), ("C", 0x2E), ("V", 0x2F), ("B", 0x30),
                                     ("N", 0x31), ("M", 0x32), (", <", 0x33), (". >", 0x34), ("/ ?", 0x35)]
        for (i, c) in z.enumerated() { key(c.0, c.1, r(2.25 + CGFloat(i), y4)) }
        word("SHIFT", .modifier(.shift), r(12.25, y4, 1.75), sound: .big)
        icon("chevron.up", Scancode.up, "up", r(14, y4), fn: ("PG UP", Scancode.pageUp))
        key("1", 0x4F, r(15, y4)); key("2", 0x50, r(16, y4)); key("3", 0x51, r(17, y4))
        word("ENTER", .key(0x11C), r(18, y4, 1, 2), sound: .big)

        // Space row
        let y5: CGFloat = 5.2
        word("WIN", .modifier(.win), r(0, y5, 1.25))
        word("ALT GR", .modifier(.alt), r(1.25, y5, 1.25))
        word("CTRL", .modifier(.ctrl), r(2.5, y5, 1.25))
        k.append(KeyDef(action: .key(Scancode.space), style: .blank, sound: .space, spoken: "space", frame: r(3.75, y5, 6.25)))
        word("ALT", .modifier(.alt), r(10, y5))
        word("FN", .fn, r(11, y5))
        word("CTRL", .modifier(.ctrl), r(12, y5))
        icon("chevron.left", Scancode.left, "left", r(13, y5), fn: ("HOME", Scancode.home))
        icon("chevron.down", Scancode.down, "down", r(14, y5), fn: ("PG DN", Scancode.pageDown))
        icon("chevron.right", Scancode.right, "right", r(15, y5), fn: ("END", Scancode.end))
        key("0", 0x52, r(16, y5)); key(".", 0x53, r(17, y5))
        return k
    }()
}

/// One keycap: a darker base for the sculpted sides, a lighter face on top, and the legend
/// printed near the top of the face. The knob is drawn as a dial with an orange cap.
@MainActor
private final class KeyCapView: UIView {
    let def: LaptopKeyboardView.KeyDef
    var unitHeight: CGFloat = 30 { didSet { if unitHeight != oldValue { setNeedsLayout() } } }
    var knobAngle: CGFloat = 0 { didSet { setNeedsLayout() } }

    private let face = UIView()
    private let faceGradient = CAGradientLayer()
    private let legend = UILabel()
    private let icon = UIImageView()
    private let dimple = UIView()
    private let indicator = UIView()
    private var palette: SkinPalette?
    private var latch: InputController.Latch = .off
    private var pressed = false
    private var showingFn = false

    private var isKnob: Bool { def.action == .knob }

    init(def: LaptopKeyboardView.KeyDef) {
        self.def = def
        super.init(frame: .zero)
        layer.cornerCurve = .continuous
        face.layer.cornerCurve = .continuous
        face.layer.insertSublayer(faceGradient, at: 0)
        face.clipsToBounds = true
        addSubview(face)
        legend.text = def.label
        legend.textAlignment = .center
        legend.adjustsFontSizeToFitWidth = true
        legend.minimumScaleFactor = 0.5
        face.addSubview(legend)
        icon.contentMode = .scaleAspectFit
        icon.image = def.symbol.flatMap { UIImage(systemName: $0) }
        icon.isHidden = def.symbol == nil
        face.addSubview(icon)
        dimple.isHidden = !(def.style == .blank && def.tint != .normal)
        face.addSubview(dimple)
        indicator.isHidden = !isKnob
        addSubview(indicator)
        isAccessibilityElement = true
        accessibilityLabel = def.spoken ?? def.label
        accessibilityTraits = .keyboardKey
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height, w = bounds.width
        if isKnob {
            let d = min(w, h)
            let base = CGRect(x: (w - d) / 2, y: (h - d) / 2, width: d, height: d)
            layer.cornerRadius = 0
            face.frame = base.insetBy(dx: d * 0.2, dy: d * 0.2)
            face.layer.cornerRadius = face.bounds.width / 2
            faceGradient.frame = face.bounds
            // The dial body is this view's own background, cut to a circle.
            layer.cornerRadius = d / 2
            indicator.bounds = CGRect(x: 0, y: 0, width: max(2, d * 0.07), height: d * 0.3)
            indicator.layer.cornerRadius = indicator.bounds.width / 2
            indicator.center = CGPoint(x: w / 2, y: h / 2)
            indicator.transform = CGAffineTransform(rotationAngle: knobAngle + .pi / 4)
            return
        }
        let r = min(6, unitHeight * 0.2)
        layer.cornerRadius = r
        let side = max(1.2, w * 0.035)
        let bottom = max(2.5, unitHeight * 0.11)
        let lift: CGFloat = pressed ? 1.2 : 0
        face.frame = CGRect(x: side, y: 1 + lift, width: w - side * 2, height: h - 1 - bottom)
        face.layer.cornerRadius = r * 0.85
        faceGradient.frame = face.bounds
        let fh = face.bounds.height, fw = face.bounds.width
        let rowFace = unitHeight - 1 - bottom
        switch def.style {
        case .letter:
            legend.font = .systemFont(ofSize: min(15, rowFace * 0.42), weight: .medium)
            legend.frame = CGRect(x: 2, y: rowFace * 0.08, width: fw - 4, height: rowFace * 0.55)
        case .word, .blank:
            legend.font = .systemFont(ofSize: min(9.5, rowFace * 0.27), weight: .semibold)
            legend.frame = CGRect(x: 2, y: rowFace * 0.1, width: fw - 4, height: rowFace * 0.4)
        }
        let iconSize = rowFace * 0.36
        icon.frame = CGRect(x: (fw - iconSize) / 2, y: rowFace * 0.14, width: iconSize, height: iconSize)
        let dd = min(fw, fh) * 0.42
        dimple.frame = CGRect(x: (fw - dd) / 2, y: (fh - dd) / 2 - fh * 0.04, width: dd, height: dd)
        dimple.layer.cornerRadius = dd / 2
    }

    func apply(_ p: SkinPalette) {
        palette = p
        legend.textColor = p.legend
        icon.tintColor = p.legend
        refresh()
    }

    func setPressed(_ down: Bool) {
        pressed = down
        refresh()
        setNeedsLayout()
    }

    func setLatch(_ l: InputController.Latch) {
        latch = l
        refresh()
    }

    func showFnLegend(_ on: Bool) {
        guard on != showingFn else { return }
        showingFn = on
        legend.text = on ? def.fnLabel : def.label
        icon.isHidden = on || def.symbol == nil
    }

    private func refresh() {
        guard let p = palette else { return }
        if isKnob {
            backgroundColor = p.knob
            layer.borderWidth = 1
            layer.borderColor = p.caseEdge.cgColor
            let cap = pressed ? p.knobCap.darker(0.12) : p.knobCap
            faceGradient.colors = [cap.darker(-0.08).cgColor, cap.cgColor]
            indicator.backgroundColor = p.knob
            return
        }
        let base: UIColor
        switch def.tint {
        case .normal: base = p.key
        case .mint: base = p.accentMint
        case .yellow: base = p.accentYellow
        case .red: base = p.accentRed
        }
        let top = def.tint == .normal ? p.keyTop : base.darker(-0.06)
        backgroundColor = def.tint == .normal ? p.keySide : base.darker(0.28)
        if pressed {
            let pressedFace = def.tint == .normal ? p.keyPressed : base.darker(0.1)
            faceGradient.colors = [pressedFace.cgColor, pressedFace.cgColor]
        } else {
            faceGradient.colors = [top.cgColor, base.cgColor]
        }
        dimple.backgroundColor = base.darker(0.08)
        face.layer.borderWidth = latch == .off ? 0 : 1.5
        face.layer.borderColor = p.latched.cgColor
        if latch == .locked {
            faceGradient.colors = [p.latched.withAlphaComponent(0.55).cgColor, p.latched.withAlphaComponent(0.4).cgColor]
        }
    }
}

struct LaptopKeyboardRepresentable: UIViewRepresentable {
    let input: InputController
    let skin: Skin

    func makeUIView(context: Context) -> LaptopKeyboardView { LaptopKeyboardView(input: input, skin: skin) }

    func updateUIView(_ uiView: LaptopKeyboardView, context: Context) {
        if uiView.skin != skin { uiView.skin = skin }
    }
}
