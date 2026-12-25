import Combine
import UIKit

/// The row of PC keys that rides above the software keyboard (and sits in the
/// trackpad deck). Modifiers are sticky: tap = next key, tap again = lock.
@MainActor
final class KeyStripView: UIInputView {
    enum Item {
        case key(String, UInt32)
        case symbol(String, UInt32, String) // SF Symbol, scancode, accessibility label
        case modifier(InputController.Modifier)
        case action(String, String, () -> Void) // symbol, label, handler
        case divider
    }

    private let input: InputController
    private var modifierButtons: [InputController.Modifier: UIButton] = [:]
    private var bag = Set<AnyCancellable>()
    /// My shortcuts ride at the start of the strip, ahead of Esc and Tab. Only the first few,
    /// so the strip stays uncluttered; the rest are under ⋯ → Send.
    private let shortcutStack = UIStackView()
    static let maxShortcuts = 6
    var onHideKeyboard: (() -> Void)?
    /// Types the phone's clipboard into the PC (wired to `SessionController.paste`).
    var onPaste: (() -> Void)?

    init(input: InputController, showsHideButton: Bool = true) {
        self.input = input
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 50), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        var items: [Item] = [
            .key("esc", Scancode.escape), .key("tab", Scancode.tab),
            .action("doc.on.clipboard", "Paste from iPhone") { [weak self] in
                Haptics.shared.play(.down)
                self?.onPaste?()
            },
            .divider,
            .modifier(.ctrl), .modifier(.alt), .modifier(.shift), .modifier(.win),
            .divider,
            .symbol("arrow.left", Scancode.left, "Left"), .symbol("arrow.up", Scancode.up, "Up"),
            .symbol("arrow.down", Scancode.down, "Down"), .symbol("arrow.right", Scancode.right, "Right"),
            .divider,
            .key("del", Scancode.delete), .key("home", Scancode.home), .key("end", Scancode.end),
            .key("pg up", Scancode.pageUp), .key("pg dn", Scancode.pageDown), .key("ins", Scancode.insert),
            .divider,
        ]
        for n in 1...12 { items.append(.key("F\(n)", Scancode.function(n))) }
        items.append(.divider)
        items.append(.key("prt sc", Scancode.printScreen))

        shortcutStack.axis = .horizontal
        shortcutStack.spacing = 6
        shortcutStack.alignment = .center
        stack.addArrangedSubview(shortcutStack)

        for item in items { stack.addArrangedSubview(makeView(for: item)) }

        var trailing: NSLayoutXAxisAnchor = trailingAnchor
        if showsHideButton {
            let hide = makeButton(symbol: "keyboard.chevron.compact.down", label: "Hide keyboard") { [weak self] in
                self?.onHideKeyboard?()
            }
            hide.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hide)
            NSLayoutConstraint.activate([
                hide.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
                hide.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            trailing = hide.leadingAnchor
        }

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailing, constant: -4),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 38),
        ])

        input.$latches
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshModifiers() }
            .store(in: &bag)
        refreshModifiers()

        // Shortcuts can be edited mid-session, so the strip follows the store.
        rebuildShortcuts(KeyShortcutStore.shared.shortcuts)
        KeyShortcutStore.shared.$shortcuts
            .receive(on: RunLoop.main)
            .sink { [weak self] list in self?.rebuildShortcuts(list) }
            .store(in: &bag)
    }

    private func rebuildShortcuts(_ list: [KeyShortcut]) {
        for v in shortcutStack.arrangedSubviews { v.removeFromSuperview() }
        let shown = Array(list.prefix(Self.maxShortcuts))
        for s in shown {
            // The shortcut's own modifiers only: sticky latches stay as they are.
            let b = makeButton(title: s.displayName) { [weak self] in
                Haptics.shared.play(.down)
                self?.input.combo(s.modifiers, s.key)
            }
            b.configuration?.titleLineBreakMode = .byTruncatingTail
            b.accessibilityLabel = s.displayName == s.label ? s.label : "\(s.displayName), \(s.label)"
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 150).isActive = true
            shortcutStack.addArrangedSubview(b)
        }
        if !shown.isEmpty { shortcutStack.addArrangedSubview(makeView(for: .divider)) }
        shortcutStack.isHidden = shown.isEmpty
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 50) }

    private func makeView(for item: Item) -> UIView {
        switch item {
        case let .key(title, sc):
            return makeButton(title: title) { [weak self] in self?.input.tap(sc) }
        case let .symbol(name, sc, label):
            return makeButton(symbol: name, label: label, repeats: true) { [weak self] in
                Haptics.shared.play(.down)
                self?.input.tap(sc)
            }
        case let .modifier(m):
            let b = makeButton(title: m.label) { [weak self] in self?.input.cycle(m) }
            modifierButtons[m] = b
            return b
        case let .action(symbol, label, handler):
            return makeButton(symbol: symbol, label: label, handler: handler)
        case .divider:
            let v = UIView()
            v.backgroundColor = UIColor.separator
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 1).isActive = true
            v.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return v
        }
    }

    private func baseConfig() -> UIButton.Configuration {
        var c = UIButton.Configuration.filled()
        c.baseBackgroundColor = UIColor.secondarySystemFill
        c.baseForegroundColor = UIColor.label
        c.cornerStyle = .medium
        c.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11)
        return c
    }

    private func makeButton(title: String, handler: @escaping () -> Void) -> UIButton {
        var c = baseConfig()
        var attr = AttributedString(title)
        attr.font = .systemFont(ofSize: 15, weight: .medium)
        c.attributedTitle = attr
        let b = UIButton(configuration: c, primaryAction: UIAction { _ in
            UIDevice.current.playInputClick()
            handler()
        })
        b.accessibilityLabel = title
        return b
    }

    private func makeButton(symbol: String, label: String, repeats: Bool = false,
                            handler: @escaping () -> Void) -> UIButton {
        var c = baseConfig()
        c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        let b = RepeatingButton(configuration: c, primaryAction: nil)
        b.repeats = repeats
        b.handler = {
            UIDevice.current.playInputClick()
            handler()
        }
        b.accessibilityLabel = label
        return b
    }

    private func refreshModifiers() {
        for (m, b) in modifierButtons {
            var c = b.configuration ?? baseConfig()
            switch input.latch(m) {
            case .off:
                c.baseBackgroundColor = .secondarySystemFill
                c.baseForegroundColor = .label
                c.subtitle = nil
            case .once:
                c.baseBackgroundColor = .tintColor
                c.baseForegroundColor = .white
                c.subtitle = nil
            case .locked:
                c.baseBackgroundColor = .tintColor
                c.baseForegroundColor = .white
                var sub = AttributedString("locked")
                sub.font = .systemFont(ofSize: 8, weight: .bold)
                c.attributedSubtitle = sub
            }
            c.titleAlignment = .center
            b.configuration = c
        }
    }
}

extension KeyStripView: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// Fires on touch-down and keeps firing while held (for arrow keys).
final class RepeatingButton: UIButton {
    var repeats = false
    var handler: (() -> Void)?
    private var timer: Timer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        addTarget(self, action: #selector(down), for: .touchDown)
        addTarget(self, action: #selector(up), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    @objc private func down() {
        handler?()
        guard repeats else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handler?() }
                }
            }
        }
    }

    @objc private func up() {
        timer?.invalidate()
        timer = nil
    }
}
