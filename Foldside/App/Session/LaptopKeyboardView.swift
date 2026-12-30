import Combine
import SwiftUI
import UIKit

/// A laptop keyboard drawn on the bottom half of the screen, sized like the iPhone keyboard
/// (15 keys across) with a suggestion bar on top, between the Esc key and the volume knob.
///
/// Keys send real key-down/key-up events, several keys can be held at once, and held keys
/// auto-repeat. Ctrl, Alt, Shift and Win are sticky: tap once for the next key, twice to lock,
/// a third time to release. Fn turns the number row into F1–F12, the arrows into
/// Home/End/PgUp/PgDn and Backspace into Delete. Slide on the knob for volume; tap it to mute.
///
/// Typing help, like the iPhone keyboard:
/// - Swipe typing: slide across the letters and lift to type a whole word.
/// - Autocorrect: a mistyped word is fixed when you type a space or punctuation after it,
///   using which keys you actually touched. The bar then offers the original to undo it.
/// - The bar suggests words as you type; tap one to use it.
/// - Dictate: tap the mic at the end of the bar and speak. The bar shows what is being heard,
///   and each finished phrase is typed into the PC. Tap the mic again, or any key, to stop.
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

    static let autocorrectKey = "laptop.autocorrect"

    /// 15 key units wide; a 0.8-unit suggestion row, a small gap, then five rows of keys.
    static let boardSize = CGSize(width: 15, height: 5.95)
    /// Where the suggestion bar sits, in key units.
    private static let suggestionFrame = CGRect(x: 1.1, y: 0, width: 11.8, height: 0.8)
    /// The Dictate button, between the suggestion bar and the volume knob.
    private static let micFrame = CGRect(x: 13, y: 0, width: 0.9, height: 0.8)

    /// Height that suits a given width: keys a little taller than wide, like the iPhone's.
    static func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        width / boardSize.width * boardSize.height * 1.08
    }

    var skin: Skin { didSet { if skin != oldValue { applySkin() } } }

    private unowned let input: InputController
    private let dictation: Dictation
    /// Starts or stops Dictate (the mic button).
    var onDictate: (() -> Void)?
    private let micButton = UIButton(type: .custom)
    private var caps: [KeyCapView] = []
    private var touchCell: [ObjectIdentifier: Int] = [:]
    private var touchScancode: [ObjectIdentifier: UInt32] = [:]
    private var fnLatch: InputController.Latch = .off
    private var repeatTimer: Timer?
    private var repeatScancode: UInt32?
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
    private var letterTouchPoint: CGPoint = .zero
    private var swipePath: [CGPoint] = []
    private var swiping = false
    private var letterHeld = false
    private var holdTimer: Timer?
    private let trail = CAShapeLayer()
    private var unitWidth: CGFloat = 30
    private var pendingSpace = false
    /// Letter touches already typed (a faster finger came down first); their lift does nothing.
    private var committedTouches = Set<ObjectIdentifier>()

    // Word tracking for autocorrect and suggestions.
    private let corrector = AutoCorrector()
    /// The word being tapped out, as typed, and where each letter's tap landed.
    private var currentWord = ""
    private var currentTaps: [CGPoint] = []
    private var currentSuggestions = AutoCorrector.Suggestions(correction: nil, others: [])
    /// The last thing typed for the user that the bar can still change: a swiped word or an
    /// autocorrection, with what to restore.
    private enum Undoable {
        case swipe(typed: String, alternatives: [String])
        case corrected(original: String, typed: String)
    }
    private var undoable: Undoable?
    private let bar = SuggestionBar()

    private var autocorrectOn: Bool { UserDefaults.standard.object(forKey: Self.autocorrectKey) as? Bool ?? true }

    init(input: InputController, skin: Skin, dictation: Dictation) {
        self.input = input
        self.skin = skin
        self.dictation = dictation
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
        bar.onTap = { [weak self] index in self?.suggestionTapped(index) }
        addSubview(bar)
        micButton.setImage(UIImage(systemName: "mic.fill",
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)),
                           for: .normal)
        micButton.layer.cornerRadius = 8
        micButton.layer.cornerCurve = .continuous
        micButton.accessibilityLabel = "Dictate"
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)
        addSubview(micButton)
        applySkin()
        input.$latches
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshLatches() }
            .store(in: &bag)
        // Both arrive just before the value changes, so each handler is given the new value.
        dictation.$isListening
            .removeDuplicates()
            .sink { [weak self] listening in self?.dictationChanged(listening: listening) }
            .store(in: &bag)
        dictation.$partial
            .sink { [weak self] text in
                guard let self, self.listening else { return }
                self.bar.showTranscript(text)
            }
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
        let gap = max(3, area.width * 0.008)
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
        let s = Self.suggestionFrame
        bar.frame = CGRect(x: area.minX + s.minX * unitW, y: area.minY + s.minY * unitH,
                           width: s.width * unitW - gap, height: s.height * unitH - gap)
        let m = Self.micFrame
        micButton.frame = CGRect(x: area.minX + m.minX * unitW, y: area.minY + m.minY * unitH,
                                 width: m.width * unitW - gap, height: m.height * unitH - gap)
        unitWidth = unitW
        decoder.centers = centers
        decoder.keyWidth = unitW
        corrector.centers = centers
        corrector.keyWidth = unitW
        trail.lineWidth = max(4, unitH * 0.16)
    }

    // MARK: Look

    private func applySkin() {
        let p = skin.palette
        backgroundColor = p.well
        layer.borderColor = p.caseEdge.cgColor
        trail.strokeColor = p.latched.withAlphaComponent(0.75).cgColor
        bar.apply(p)
        refreshMic()
        for cap in caps { cap.apply(p) }
        refreshLatches()
    }

    // MARK: Dictate

    /// Whether Dictate is listening, as last reported (the bar shows the transcript meanwhile).
    private var listening = false

    @objc private func micTapped() {
        onDictate?()
    }

    private func dictationChanged(listening: Bool) {
        guard listening != self.listening else { return }
        self.listening = listening
        refreshMic()
        if listening {
            // Dictated text follows whatever was typed: finish the word in progress first.
            commitPendingSpace()
            undoable = nil
            resetWord()
            bar.showTranscript("")
        } else {
            bar.showTranscript(nil)
        }
    }

    /// The mic is drawn like the bar it sits beside, and filled in while listening.
    private func refreshMic() {
        let p = skin.palette
        micButton.backgroundColor = listening ? p.latched : p.keySide
        micButton.tintColor = listening ? p.key : p.legend
        micButton.accessibilityValue = listening ? "Listening" : nil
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
            let point = touch.location(in: self)
            guard let i = cellIndex(at: point) else { continue }
            let id = ObjectIdentifier(touch)
            let def = caps[i].def
            // Typing takes over from Dictate; what was heard so far is typed first.
            if listening, def.action != .knob { dictation.stop() }
            if def.action == .knob {
                guard knobTouch == nil else { continue }
                knobTouch = id
                knobStart = point
                knobSteps = 0
                knobMoved = false
                touchCell[id] = i
                caps[i].setPressed(true)
                continue
            }
            touchCell[id] = i
            // Light tap on key-down; modifiers and Fn get a firmer tap when they latch or
            // lock (in the switch below), so they're left out here.
            switch def.action {
            case .modifier, .fn: break
            default: Haptics.shared.play(.down)
            }
            KeySounds.shared.play(def.sound)
            caps[i].setPressed(true)
            if def.isLetter, typingHelpAllowed, !swiping {
                // Fast typing: the previous letter's finger is still down. It can't become a
                // swipe any more, so type it now.
                if let prev = letterTouch, !letterHeld, let pi = touchCell[prev] {
                    holdTimer?.invalidate()
                    commitLetterTap(cell: pi, point: letterTouchPoint)
                    committedTouches.insert(prev)
                }
                // Wait to see whether this becomes a swipe, a tap or a hold.
                letterTouch = id
                letterTouchPoint = point
                swipePath = [point]
                swiping = false
                letterHeld = false
                holdTimer?.invalidate()
                holdTimer = Timer.scheduledTimer(timeInterval: 0.42, target: self, selector: #selector(letterHoldFired),
                                                 userInfo: nil, repeats: false)
                continue
            }
            switch def.action {
            case let .modifier(m):
                input.cycle(m)
                Haptics.shared.play(input.latch(m) == .off ? .up : .latch)
            case .fn:
                fnLatch = fnLatch == .off ? .once : (fnLatch == .once ? .locked : .off)
                refreshLatches()
                Haptics.shared.play(fnLatch == .off ? .up : .latch)
            case .caps:
                input.press(Scancode.capsLock)
                input.release(Scancode.capsLock)
            case let .key(sc):
                let code = (fnLatch != .off ? def.fnScancode : nil) ?? sc
                if handleTypingKey(code, def: def) { continue }
                touchScancode[id] = code
                input.press(code)
                startRepeat(code)
            case .knob:
                break
            }
        }
        Haptics.shared.prepare()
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
            Haptics.shared.play(.tick)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches, cancelled: true) }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard let i = touchCell.removeValue(forKey: id) else { continue }
            if !touchCell.values.contains(i) { caps[i].setPressed(false) }
            if committedTouches.remove(id) != nil {
                KeySounds.shared.play(.up)
                Haptics.shared.play(.up)
                continue
            }
            if id == letterTouch {
                finishLetter(id: id, cell: i, cancelled: cancelled)
                continue
            }
            if id == knobTouch {
                knobTouch = nil
                if !knobMoved && !cancelled {
                    KeySounds.shared.play(.down)
                    Haptics.shared.play(.down)
                    input.press(Scancode.volumeMute)
                    input.release(Scancode.volumeMute)
                }
                continue
            }
            KeySounds.shared.play(caps[i].def.sound == .space ? .spaceUp : .up)
            Haptics.shared.play(.up)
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

    // MARK: Typing help (swipe, autocorrect, suggestions)

    private var typingHelpAllowed: Bool {
        fnLatch == .off && input.latch(.ctrl) == .off && input.latch(.alt) == .off && input.latch(.win) == .off
    }

    /// Keys that end or edit a word. Returns true when the key press was fully handled here.
    private func handleTypingKey(_ code: UInt32, def: KeyDef) -> Bool {
        guard typingHelpAllowed else {
            resetWord()
            return false
        }
        if code == Scancode.backspace {
            if case let .swipe(typed, _)? = undoable {
                // Backspace right after a swipe removes the whole word.
                erase(typed.count)
                undoable = nil
                pendingSpace = false
                resetWord()
                return true
            }
            undoable = nil
            pendingSpace = false
            if !currentWord.isEmpty {
                currentWord.removeLast()
                if !currentTaps.isEmpty { currentTaps.removeLast() }
                refreshSuggestions()
            }
            return false
        }
        if def.isLetter { return false }
        let punctuation: Set<UInt32> = [Scancode.space, Scancode.enter, Scancode.tab,
                                        0x33, 0x34, 0x35, 0x27, 0x28, 0x1A, 0x1B, 0x2B, 0x0C, 0x0D, 0x29]
        let digits: Set<UInt32> = [0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B]
        // Shifted digits are punctuation (! @ # ...); plain digits just end the word below.
        if punctuation.contains(code) || (digits.contains(code) && input.latch(.shift) != .off) {
            pendingSpace = false
            autocorrectCurrentWord(beforeSpace: code == Scancode.space && input.latch(.shift) == .off)
            return false
        }
        // Arrows and other keys move the caret: whatever was being typed is no longer a word.
        undoable = nil
        pendingSpace = false
        resetWord()
        return false
    }

    private func autocorrectCurrentWord(beforeSpace: Bool) {
        defer { resetWord(keepBar: true) }
        undoable = nil
        guard autocorrectOn, currentWord.count >= 2, let fix = currentSuggestions.correction, fix != currentWord else {
            bar.clear()
            return
        }
        erase(currentWord.count)
        input.typeRaw(fix)
        if beforeSpace {
            undoable = .corrected(original: currentWord, typed: fix)
            bar.show([.init(text: "\u{201C}\(currentWord)\u{201D}", highlighted: false),
                      .init(text: fix, highlighted: true)])
        } else {
            bar.clear()
        }
    }

    private func resetWord(keepBar: Bool = false) {
        currentWord = ""
        currentTaps = []
        currentSuggestions = AutoCorrector.Suggestions(correction: nil, others: [])
        if !keepBar { bar.clear() }
    }

    private func refreshSuggestions() {
        // The bar is showing what Dictate hears.
        guard !listening else { return }
        guard !currentWord.isEmpty else {
            bar.clear()
            return
        }
        currentSuggestions = corrector.suggestions(for: currentWord, taps: currentTaps)
        var items: [SuggestionBar.Item] = [.init(text: "\u{201C}\(currentWord)\u{201D}", highlighted: false)]
        if let c = currentSuggestions.correction, autocorrectOn {
            items.append(.init(text: c, highlighted: true))
        }
        items += currentSuggestions.others.map { .init(text: $0, highlighted: false) }
        bar.show(Array(items.prefix(3)))
    }

    private func suggestionTapped(_ index: Int) {
        KeySounds.shared.play(.down)
        Haptics.shared.play(.tick)
        switch undoable {
        case let .corrected(original, typed)?:
            // Put back what was typed (the bar's first item), keeping the space after it.
            guard index == 0 else { return }
            erase(typed.count + 1)
            input.typeRaw(original + " ")
            undoable = nil
            bar.clear()
            return
        case let .swipe(typed, alternatives)?:
            guard index < alternatives.count else { return }
            let lead = typed.hasPrefix(" ") ? " " : ""
            erase(typed.count)
            let text = lead + alternatives[index]
            input.typeRaw(text)
            undoable = .swipe(typed: text, alternatives: alternatives)
            bar.show(alternatives.map { .init(text: $0, highlighted: $0 == alternatives[index]) })
            return
        case nil:
            break
        }
        // A suggestion for the word being typed: replace it and add a space.
        guard !currentWord.isEmpty else { return }
        var options = [currentWord]
        if let c = currentSuggestions.correction, autocorrectOn { options.append(c) }
        options += currentSuggestions.others
        guard index < options.count else { return }
        erase(currentWord.count)
        input.typeRaw(options[index] + " ")
        resetWord()
    }

    private func erase(_ count: Int) {
        for _ in 0..<max(0, count) { input.tapRaw(Scancode.backspace) }
    }

    private func trackSwipe(_ touch: UITouch, event: UIEvent?) {
        guard !letterHeld, let id = letterTouch, let startCell = touchCell[id] else { return }
        for t in event?.coalescedTouches(for: touch) ?? [touch] { swipePath.append(t.location(in: self)) }
        let p = touch.location(in: self)
        if !swiping {
            guard hypot(p.x - letterTouchPoint.x, p.y - letterTouchPoint.y) > unitWidth * 0.6,
                  let j = cellIndex(at: p), j != startCell, caps[j].def.isLetter else { return }
            swiping = true
            holdTimer?.invalidate()
            caps[startCell].setPressed(false)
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
        undoable = nil
        resetWord()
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
        KeySounds.shared.play(.up)
        Haptics.shared.play(.up)
        if letterHeld {
            letterHeld = false
            if let code = touchScancode.removeValue(forKey: id) {
                if repeatScancode == code { stopRepeat() }
                input.release(code)
            }
        } else if !cancelled {
            commitLetterTap(cell: i, point: letterTouchPoint)
        }
    }

    /// Types a tapped letter and adds it to the word being tracked for autocorrect.
    private func commitLetterTap(cell i: Int, point: CGPoint) {
        guard case let .key(sc) = caps[i].def.action else { return }
        commitPendingSpace()
        undoable = nil
        let shifted = input.latch(.shift) != .off
        input.press(sc)
        input.release(sc)
        if let c = caps[i].def.label.first {
            currentWord.append(shifted ? Character(c.uppercased()) : Character(c.lowercased()))
            currentTaps.append(point)
            refreshSuggestions()
        }
    }

    private func commitPendingSpace() {
        if pendingSpace { input.typeRaw(" ") }
        pendingSpace = false
    }

    private func commitSwipe(_ path: [CGPoint]) {
        let words = decoder.decode(path)
        guard let best = words.first else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        let casing: (String) -> String
        switch input.latch(.shift) {
        case .once:
            casing = { $0.prefix(1).uppercased() + $0.dropFirst() }
            input.consumeOnce(.shift)
        case .locked:
            casing = { $0.uppercased() }
        case .off:
            casing = { $0 }
        }
        // A swipe right after a tapped word starts a new word.
        if !currentWord.isEmpty { pendingSpace = true }
        resetWord()
        let alternatives = Array(words.map(casing).prefix(3))
        let text = (pendingSpace ? " " : "") + casing(best)
        input.typeRaw(text)
        undoable = .swipe(typed: text, alternatives: alternatives)
        pendingSpace = true
        bar.show(alternatives.map { .init(text: $0, highlighted: $0 == casing(best)) })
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
        if code == Scancode.backspace, !currentWord.isEmpty {
            currentWord.removeLast()
            if !currentTaps.isEmpty { currentTaps.removeLast() }
            refreshSuggestions()
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatScancode = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            KeySounds.shared.prepare()
            Haptics.shared.prepare()
            return
        }
        stopRepeat()
        for code in touchScancode.values { input.release(code) }
        touchScancode.removeAll()
        touchCell.removeAll()
        committedTouches.removeAll()
        knobTouch = nil
        letterTouch = nil
        swiping = false
        letterHeld = false
        holdTimer?.invalidate()
        trail.isHidden = true
        undoable = nil
        pendingSpace = false
        resetWord()
        // The keyboard is going away (layout switch, session closed): stop listening too.
        if listening { dictation.stop() }
    }

    // MARK: Key map (US layout)

    static let keys: [KeyDef] = {
        var k: [KeyDef] = []
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 1, _ h: CGFloat = 1) -> CGRect {
            CGRect(x: x, y: y, width: w, height: h)
        }
        func key(_ label: String, _ sc: UInt32, _ frame: CGRect, fn: (String, UInt32)? = nil) {
            k.append(KeyDef(label: label, action: .key(sc), fnLabel: fn?.0, fnScancode: fn?.1, frame: frame))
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

        // Top: Esc, the suggestion bar (drawn separately), and the volume knob.
        k.append(KeyDef(action: .key(Scancode.escape), style: .blank, tint: .mint, spoken: "escape", frame: r(0, 0, 1, 0.8)))
        k.append(KeyDef(action: .knob, style: .blank, spoken: "volume knob", frame: r(14, 0, 1, 0.8)))

        // Number row; with Fn it is F1–F12.
        let y1: CGFloat = 0.95
        let numbers: [(String, UInt32)] = [("` ~", 0x29), ("1 !", 0x02), ("2 @", 0x03), ("3 #", 0x04), ("4 $", 0x05),
                                           ("5 %", 0x06), ("6 ^", 0x07), ("7 &", 0x08), ("8 *", 0x09), ("9 (", 0x0A),
                                           ("0 )", 0x0B), ("- _", 0x0C), ("= +", 0x0D)]
        for (i, n) in numbers.enumerated() {
            let fn: (String, UInt32)? = (1...12).contains(i) ? ("F\(i)", Scancode.function(i)) : nil
            key(n.0, n.1, r(CGFloat(i), y1), fn: fn)
        }
        word("BACKSPACE", .key(Scancode.backspace), r(13, y1, 2), fn: ("DELETE", Scancode.delete), sound: .big)

        // Top letter row
        let y2 = y1 + 1
        word("TAB", .key(Scancode.tab), r(0, y2, 1.5))
        let q: [(String, UInt32)] = [("Q", 0x10), ("W", 0x11), ("E", 0x12), ("R", 0x13), ("T", 0x14),
                                     ("Y", 0x15), ("U", 0x16), ("I", 0x17), ("O", 0x18), ("P", 0x19),
                                     ("[ {", 0x1A), ("] }", 0x1B)]
        for (i, c) in q.enumerated() { key(c.0, c.1, r(1.5 + CGFloat(i), y2)) }
        key("\\ |", 0x2B, r(13.5, y2, 1.5))

        // Home row
        let y3 = y2 + 1
        word("CAPS", .caps, r(0, y3, 1.75))
        let a: [(String, UInt32)] = [("A", 0x1E), ("S", 0x1F), ("D", 0x20), ("F", 0x21), ("G", 0x22),
                                     ("H", 0x23), ("J", 0x24), ("K", 0x25), ("L", 0x26), ("; :", 0x27), ("' \"", 0x28)]
        for (i, c) in a.enumerated() { key(c.0, c.1, r(1.75 + CGFloat(i), y3)) }
        word("ENTER", .key(Scancode.enter), r(12.75, y3, 2.25), sound: .big)

        // Bottom letter row
        let y4 = y3 + 1
        word("SHIFT", .modifier(.shift), r(0, y4, 2.25), sound: .big)
        let z: [(String, UInt32)] = [("Z", 0x2C), ("X", 0x2D), ("C", 0x2E), ("V", 0x2F), ("B", 0x30),
                                     ("N", 0x31), ("M", 0x32), (", <", 0x33), (". >", 0x34), ("/ ?", 0x35)]
        for (i, c) in z.enumerated() { key(c.0, c.1, r(2.25 + CGFloat(i), y4)) }
        word("SHIFT", .modifier(.shift), r(12.25, y4, 2.75), sound: .big)

        // Space row with half-height arrows, like a laptop.
        let y5 = y4 + 1
        word("CTRL", .modifier(.ctrl), r(0, y5, 1.25))
        word("FN", .fn, r(1.25, y5))
        word("WIN", .modifier(.win), r(2.25, y5, 1.25))
        word("ALT", .modifier(.alt), r(3.5, y5, 1.25))
        k.append(KeyDef(action: .key(Scancode.space), style: .blank, sound: .space, spoken: "space", frame: r(4.75, y5, 5.25)))
        word("ALT", .modifier(.alt), r(10, y5))
        word("CTRL", .modifier(.ctrl), r(11, y5))
        icon("chevron.left", Scancode.left, "left", r(12, y5 + 0.5, 1, 0.5), fn: ("HOME", Scancode.home))
        icon("chevron.up", Scancode.up, "up", r(13, y5, 1, 0.5), fn: ("PG UP", Scancode.pageUp))
        icon("chevron.down", Scancode.down, "down", r(13, y5 + 0.5, 1, 0.5), fn: ("PG DN", Scancode.pageDown))
        icon("chevron.right", Scancode.right, "right", r(14, y5 + 0.5, 1, 0.5), fn: ("END", Scancode.end))
        return k
    }()
}

/// The iPhone-style suggestion bar above the keys: up to three words, the likely one bold.
@MainActor
private final class SuggestionBar: UIView {
    struct Item {
        var text: String
        var highlighted: Bool
    }

    var onTap: ((Int) -> Void)?
    private var buttons: [UIButton] = []
    private var dividers: [UIView] = []
    private var palette: SkinPalette?
    /// What Dictate is hearing, shown in place of the suggestions while it listens.
    private let transcript = UILabel()
    private var items: [Item] = []
    private var showingTranscript = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        for i in 0..<3 {
            let b = UIButton(type: .custom)
            b.tag = i
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.6
            b.titleLabel?.lineBreakMode = .byTruncatingMiddle
            b.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
            addSubview(b)
            buttons.append(b)
        }
        for _ in 0..<2 {
            let d = UIView()
            addSubview(d)
            dividers.append(d)
        }
        transcript.font = .systemFont(ofSize: 15, weight: .regular)
        transcript.textAlignment = .center
        // A long phrase keeps its latest words in view.
        transcript.lineBreakMode = .byTruncatingHead
        transcript.isHidden = true
        addSubview(transcript)
        clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width / 3
        for (i, b) in buttons.enumerated() {
            b.frame = CGRect(x: CGFloat(i) * w + 4, y: 0, width: w - 8, height: bounds.height)
        }
        for (i, d) in dividers.enumerated() {
            d.frame = CGRect(x: CGFloat(i + 1) * w - 0.5, y: bounds.height * 0.25, width: 1, height: bounds.height * 0.5)
        }
        transcript.frame = bounds.insetBy(dx: 10, dy: 0)
    }

    func apply(_ p: SkinPalette) {
        palette = p
        backgroundColor = p.keySide
        for d in dividers { d.backgroundColor = p.legendDim.withAlphaComponent(0.35) }
        refreshTranscript()
        show(items)
    }

    /// Shows the words being dictated instead of suggestions ("" while nothing has been heard
    /// yet); `nil` goes back to the suggestions.
    func showTranscript(_ text: String?) {
        showingTranscript = text != nil
        transcript.text = (text ?? "").isEmpty ? "Listening…" : text
        refreshTranscript()
        show(items)
    }

    private func refreshTranscript() {
        transcript.isHidden = !showingTranscript
        let heard = transcript.text != "Listening…"
        transcript.textColor = heard ? (palette?.legend ?? .white) : (palette?.legendDim ?? .lightGray)
    }

    func show(_ items: [Item]) {
        self.items = items
        guard !showingTranscript else {
            for b in buttons { b.isHidden = true }
            for d in dividers { d.isHidden = true }
            return
        }
        let p = palette
        for (i, b) in buttons.enumerated() {
            if i < items.count {
                b.isHidden = false
                b.setTitle(items[i].text, for: .normal)
                b.setTitleColor(items[i].highlighted ? (p?.latched ?? .white) : (p?.legend ?? .white), for: .normal)
                b.titleLabel?.font = .systemFont(ofSize: 15, weight: items[i].highlighted ? .semibold : .regular)
            } else {
                b.isHidden = true
            }
        }
        for (i, d) in dividers.enumerated() { d.isHidden = i + 1 >= items.count }
    }

    func clear() { show([]) }

    @objc private func tapped(_ sender: UIButton) { onTap?(sender.tag) }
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
    let controller: SessionController
    let skin: Skin

    func makeUIView(context: Context) -> LaptopKeyboardView {
        let view = LaptopKeyboardView(input: controller.input, skin: skin, dictation: controller.dictation)
        let owner = controller
        view.onDictate = { [weak owner] in owner?.toggleDictation() }
        return view
    }

    func updateUIView(_ uiView: LaptopKeyboardView, context: Context) {
        if uiView.skin != skin { uiView.skin = skin }
    }
}
