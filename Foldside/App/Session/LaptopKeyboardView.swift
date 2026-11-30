import Combine
import SwiftUI
import UIKit

/// A full Windows laptop keyboard drawn on the bottom half of the screen.
///
/// Keys send real key-down/key-up events (so shortcuts and games see them as a keyboard),
/// several keys can be held at once, and held keys auto-repeat. Ctrl, Alt, Shift and Win are
/// sticky: tap once for the next key, twice to lock, a third time to release. Fn turns the
/// arrows into Home/End/PgUp/PgDn and Backspace into Delete.
@MainActor
final class LaptopKeyboardView: UIView {
    enum Action: Equatable {
        case key(UInt32)
        case modifier(InputController.Modifier)
        case fn
        case caps
    }

    struct KeyDef {
        var label: String
        var shifted: String?
        var action: Action
        var fnLabel: String?
        var fnScancode: UInt32?
        /// Word legends (Tab, Shift…) are drawn smaller than letters.
        var small: Bool
    }

    enum Slot {
        case full(KeyDef, CGFloat)            // width in key units
        case low(KeyDef, CGFloat)             // bottom half only (← and →)
        case stack(KeyDef, KeyDef, CGFloat)   // top and bottom halves (↑ over ↓)
    }

    struct Row {
        var slots: [Slot]
        var height: CGFloat                   // in row units
    }

    /// Height that suits a given width (keys a little wider than tall, like a laptop).
    static func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let unit = width / 15
        return unit * rows.reduce(0) { $0 + $1.height } * 0.9
    }

    var skin: Skin { didSet { if skin != oldValue { applySkin() } } }

    private unowned let input: InputController
    private var caps: [KeyCapView] = []
    private var defs: [KeyDef] = []
    private var touchCell: [ObjectIdentifier: Int] = [:]
    private var touchScancode: [ObjectIdentifier: UInt32] = [:]
    private var fnLatch: InputController.Latch = .off
    private var repeatTimer: Timer?
    private var repeatScancode: UInt32?
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private var bag = Set<AnyCancellable>()

    init(input: InputController, skin: Skin) {
        self.input = input
        self.skin = skin
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous

        for row in Self.rows {
            for slot in row.slots {
                switch slot {
                case let .full(d, _), let .low(d, _): add(d)
                case let .stack(top, bottom, _): add(top); add(bottom)
                }
            }
        }
        applySkin()
        input.$latches
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshLatches() }
            .store(in: &bag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func add(_ def: KeyDef) {
        let cap = KeyCapView(def: def)
        cap.isUserInteractionEnabled = false
        addSubview(cap)
        caps.append(cap)
        defs.append(def)
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let pad = max(4, bounds.width * 0.012)
        let area = bounds.insetBy(dx: pad, dy: pad)
        guard area.width > 0, area.height > 0 else { return }
        let gap = max(3, area.width * 0.0085)
        let unitW = (area.width + gap) / 15
        let totalRowUnits = Self.rows.reduce(0) { $0 + $1.height }
        let unitH = (area.height + gap) / totalRowUnits

        var index = 0
        var y = area.minY
        for row in Self.rows {
            let rowH = row.height * unitH - gap
            var x = area.minX
            for slot in row.slots {
                switch slot {
                case let .full(_, w):
                    caps[index].frame = CGRect(x: x, y: y, width: w * unitW - gap, height: rowH)
                    index += 1
                    x += w * unitW
                case let .low(_, w):
                    let half = (rowH - gap) / 2
                    caps[index].frame = CGRect(x: x, y: y + half + gap, width: w * unitW - gap, height: half)
                    index += 1
                    x += w * unitW
                case let .stack(_, _, w):
                    let half = (rowH - gap) / 2
                    caps[index].frame = CGRect(x: x, y: y, width: w * unitW - gap, height: half)
                    caps[index + 1].frame = CGRect(x: x, y: y + half + gap, width: w * unitW - gap, height: half)
                    index += 2
                    x += w * unitW
                }
            }
            y += row.height * unitH
        }
        let letterHeight = (Self.rows[2].height * unitH - gap)
        for cap in caps { cap.layoutLegends(letterHeight: letterHeight) }
    }

    // MARK: Look

    private func applySkin() {
        let p = skin.palette
        backgroundColor = p.well
        for cap in caps { cap.apply(p) }
        refreshLatches()
    }

    private func refreshLatches() {
        let p = skin.palette
        for (i, def) in defs.enumerated() {
            let latch: InputController.Latch
            switch def.action {
            case let .modifier(m): latch = input.latch(m)
            case .fn: latch = fnLatch
            default: continue
            }
            caps[i].setLatch(latch, palette: p)
        }
        for (i, def) in defs.enumerated() {
            caps[i].showFnLegend(fnLatch != .off && def.fnLabel != nil)
        }
    }

    // MARK: Touches

    private func cellIndex(at point: CGPoint) -> Int? {
        var best: (Int, CGFloat)?
        for (i, cap) in caps.enumerated() {
            let f = cap.frame
            if f.insetBy(dx: -3, dy: -3).contains(point) { return i }
            let dx = max(f.minX - point.x, 0, point.x - f.maxX)
            let dy = max(f.minY - point.y, 0, point.y - f.maxY)
            let d = hypot(dx, dy)
            if d < 14, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let i = cellIndex(at: touch.location(in: self)) else { continue }
            let id = ObjectIdentifier(touch)
            touchCell[id] = i
            haptic.impactOccurred(intensity: 0.55)
            caps[i].setPressed(true, palette: skin.palette)
            let def = defs[i]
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
            }
        }
        haptic.prepare()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Like a real keyboard, a key stays pressed until the finger lifts.
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches) }

    private func finish(_ touches: Set<UITouch>) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard let i = touchCell.removeValue(forKey: id) else { continue }
            if !touchCell.values.contains(i) { caps[i].setPressed(false, palette: skin.palette) }
            if let code = touchScancode.removeValue(forKey: id) {
                if repeatScancode == code { stopRepeat() }
                input.release(code)
                if fnLatch == .once, defs[i].fnScancode != nil {
                    fnLatch = .off
                    refreshLatches()
                }
            }
        }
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
            for (id, code) in touchScancode { input.release(code); touchScancode[id] = nil }
            touchCell.removeAll()
        }
    }

    // MARK: Key map (US layout, Windows laptop arrangement)

    private static func key(_ label: String, _ sc: UInt32, _ shifted: String? = nil) -> KeyDef {
        KeyDef(label: label, shifted: shifted, action: .key(sc), fnLabel: nil, fnScancode: nil, small: false)
    }

    private static func word(_ label: String, _ action: Action, fn: (String, UInt32)? = nil) -> KeyDef {
        KeyDef(label: label, shifted: nil, action: action, fnLabel: fn?.0, fnScancode: fn?.1, small: true)
    }

    private static func letters(_ s: String, _ codes: [UInt32]) -> [Slot] {
        zip(s, codes).map { .full(key(String($0), $1), 1) }
    }

    static let rows: [Row] = {
        var fnRow: [Slot] = [.full(word("esc", .key(Scancode.escape)), 1.5)]
        for n in 1...12 { fnRow.append(.full(word("F\(n)", .key(Scancode.function(n))), 1)) }
        fnRow.append(.full(word("del", .key(Scancode.delete), fn: ("ins", Scancode.insert)), 1.5))

        let numbers: [(String, String, UInt32)] = [
            ("`", "~", 0x29), ("1", "!", 0x02), ("2", "@", 0x03), ("3", "#", 0x04), ("4", "$", 0x05),
            ("5", "%", 0x06), ("6", "^", 0x07), ("7", "&", 0x08), ("8", "*", 0x09), ("9", "(", 0x0A),
            ("0", ")", 0x0B), ("-", "_", 0x0C), ("=", "+", 0x0D),
        ]
        var numberRow: [Slot] = numbers.map { .full(key($0.0, $0.2, $0.1), 1) }
        numberRow.append(.full(word("backspace", .key(Scancode.backspace), fn: ("delete", Scancode.delete)), 2))

        var top: [Slot] = [.full(word("tab", .key(Scancode.tab)), 1.5)]
        top += letters("QWERTYUIOP", [0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19])
        top += [.full(key("[", 0x1A, "{"), 1), .full(key("]", 0x1B, "}"), 1), .full(key("\\", 0x2B, "|"), 1.5)]

        var home: [Slot] = [.full(word("caps lock", .caps), 1.75)]
        home += letters("ASDFGHJKL", [0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26])
        home += [.full(key(";", 0x27, ":"), 1), .full(key("'", 0x28, "\""), 1),
                 .full(word("enter", .key(Scancode.enter)), 2.25)]

        var bottom: [Slot] = [.full(word("shift", .modifier(.shift)), 2.25)]
        bottom += letters("ZXCVBNM", [0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32])
        bottom += [.full(key(",", 0x33, "<"), 1), .full(key(".", 0x34, ">"), 1), .full(key("/", 0x35, "?"), 1),
                   .full(word("shift", .modifier(.shift)), 2.75)]

        let space: [Slot] = [
            .full(word("ctrl", .modifier(.ctrl)), 1.25),
            .full(word("fn", .fn), 1),
            .full(word("win", .modifier(.win)), 1.25),
            .full(word("alt", .modifier(.alt)), 1.25),
            .full(KeyDef(label: "", shifted: nil, action: .key(Scancode.space), fnLabel: nil, fnScancode: nil, small: true), 5),
            .full(word("alt", .modifier(.alt)), 1.25),
            .full(word("ctrl", .modifier(.ctrl)), 1),
            .low(word("←", .key(Scancode.left), fn: ("home", Scancode.home)), 1),
            .stack(word("↑", .key(Scancode.up), fn: ("pg up", Scancode.pageUp)),
                   word("↓", .key(Scancode.down), fn: ("pg dn", Scancode.pageDown)), 1),
            .low(word("→", .key(Scancode.right), fn: ("end", Scancode.end)), 1),
        ]

        return [
            Row(slots: fnRow, height: 0.68),
            Row(slots: numberRow, height: 1),
            Row(slots: top, height: 1),
            Row(slots: home, height: 1),
            Row(slots: bottom, height: 1),
            Row(slots: space, height: 1),
        ]
    }()
}

/// One key cap: rounded face, a bottom edge for depth, and its legends.
@MainActor
private final class KeyCapView: UIView {
    let def: KeyDef
    private let main = UILabel()
    private let upper = UILabel()
    private var latch: InputController.Latch = .off
    private var pressed = false
    private var showingFn = false
    private var palette: SkinPalette?

    typealias KeyDef = LaptopKeyboardView.KeyDef

    init(def: KeyDef) {
        self.def = def
        super.init(frame: .zero)
        layer.cornerCurve = .continuous
        layer.shadowOpacity = 1
        layer.shadowRadius = 0
        layer.shadowOffset = CGSize(width: 0, height: 1.2)
        main.text = def.label
        main.textAlignment = .center
        main.adjustsFontSizeToFitWidth = true
        main.minimumScaleFactor = 0.5
        upper.text = def.shifted
        upper.textAlignment = .center
        upper.isHidden = def.shifted == nil
        addSubview(upper)
        addSubview(main)
        isAccessibilityElement = true
        accessibilityLabel = def.label.isEmpty ? "space" : def.label
        accessibilityTraits = .keyboardKey
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func layoutLegends(letterHeight: CGFloat) {
        layer.cornerRadius = min(7, bounds.height * 0.18)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
        let big = min(19, letterHeight * 0.4)
        let small = min(12, letterHeight * 0.27)
        let isArrow = ["←", "→", "↑", "↓"].contains(def.label) && !showingFn
        main.font = def.small && !isArrow
            ? .systemFont(ofSize: small, weight: .medium)
            : .systemFont(ofSize: isArrow ? min(13, bounds.height * 0.62) : big, weight: .regular)
        if def.shifted != nil {
            upper.font = .systemFont(ofSize: small, weight: .regular)
            let h = bounds.height
            upper.frame = CGRect(x: 2, y: h * 0.1, width: bounds.width - 4, height: h * 0.38)
            main.frame = CGRect(x: 2, y: h * 0.46, width: bounds.width - 4, height: h * 0.44)
        } else {
            main.frame = bounds.insetBy(dx: 3, dy: 1)
        }
    }

    func apply(_ p: SkinPalette) {
        palette = p
        layer.shadowColor = p.keyEdge.cgColor
        main.textColor = p.legend
        upper.textColor = p.legendDim
        refresh()
    }

    func setPressed(_ down: Bool, palette p: SkinPalette) {
        pressed = down
        palette = p
        refresh()
    }

    func setLatch(_ l: InputController.Latch, palette p: SkinPalette) {
        latch = l
        palette = p
        refresh()
    }

    func showFnLegend(_ on: Bool) {
        guard on != showingFn else { return }
        showingFn = on
        main.text = on ? def.fnLabel : def.label
        layoutLegends(letterHeight: bounds.height)
        setNeedsLayout()
    }

    private func refresh() {
        guard let p = palette else { return }
        switch latch {
        case .locked:
            backgroundColor = p.latched.withAlphaComponent(0.55)
        default:
            backgroundColor = pressed ? p.keyPressed : p.key
        }
        layer.borderWidth = latch == .off ? 0 : 1.5
        layer.borderColor = p.latched.cgColor
        transform = pressed ? CGAffineTransform(translationX: 0, y: 1) : .identity
        layer.shadowOffset = CGSize(width: 0, height: pressed ? 0.3 : 1.2)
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
