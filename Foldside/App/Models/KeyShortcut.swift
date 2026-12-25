import SwiftUI

/// A key combination the user saved under My shortcuts: any of Ctrl / Alt / Shift / Win plus one
/// key, in the app's set-1 codes (see `Scancode`). Shortcuts are global, not per computer.
struct KeyShortcut: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var modifiers: [UInt32]
    var key: UInt32

    /// The combination spelled out, like "Ctrl+Shift+T".
    var label: String {
        let mods = KeyShortcut.modifierOptions.filter { modifiers.contains($0.code) }.map(\.name)
        return (mods + [KeyShortcut.keyName(key)]).joined(separator: "+")
    }

    /// What the menu and the key strip show: the name, or the combination if it has none.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? label : trimmed
    }

    /// True when `other` sends the same keys, whatever it is called.
    func sendsSameKeys(as other: KeyShortcut) -> Bool {
        key == other.key && Set(modifiers) == Set(other.modifiers)
    }

    // MARK: Keys on offer

    /// One entry in the modifier toggles or the key picker.
    struct KeyOption: Identifiable, Hashable {
        let name: String
        let code: UInt32
        var id: UInt32 { code }
    }

    struct KeyGroup: Identifiable {
        let title: String
        let keys: [KeyOption]
        var id: String { title }
    }

    /// The four modifiers, in the order they are written and pressed (Win+Ctrl+Alt+Shift).
    static let modifierOptions: [KeyOption] = [
        KeyOption(name: "Win", code: Scancode.lwin),
        KeyOption(name: "Ctrl", code: Scancode.lctrl),
        KeyOption(name: "Alt", code: Scancode.lalt),
        KeyOption(name: "Shift", code: Scancode.lshift),
    ]

    /// `modifiers` reduced to the four above, in that order.
    static func ordered(_ modifiers: [UInt32]) -> [UInt32] {
        modifierOptions.map(\.code).filter { modifiers.contains($0) }
    }

    /// Everything the key picker lists, grouped.
    static let keyGroups: [KeyGroup] = {
        func characters(_ s: String) -> [KeyOption] {
            s.compactMap { c in
                Scancode.fromCharacter(c).map { KeyOption(name: String(c).uppercased(), code: $0.code) }
            }
        }
        return [
            KeyGroup(title: "Letters", keys: characters("abcdefghijklmnopqrstuvwxyz")),
            KeyGroup(title: "Digits", keys: characters("1234567890")),
            KeyGroup(title: "Function keys", keys: (1...12).map { KeyOption(name: "F\($0)", code: Scancode.function($0)) }),
            KeyGroup(title: "Navigation", keys: [
                KeyOption(name: "Left", code: Scancode.left), KeyOption(name: "Up", code: Scancode.up),
                KeyOption(name: "Down", code: Scancode.down), KeyOption(name: "Right", code: Scancode.right),
                KeyOption(name: "Home", code: Scancode.home), KeyOption(name: "End", code: Scancode.end),
                KeyOption(name: "PgUp", code: Scancode.pageUp), KeyOption(name: "PgDn", code: Scancode.pageDown),
            ]),
            KeyGroup(title: "Editing", keys: [
                KeyOption(name: "Esc", code: Scancode.escape), KeyOption(name: "Tab", code: Scancode.tab),
                KeyOption(name: "Enter", code: Scancode.enter), KeyOption(name: "Space", code: Scancode.space),
                KeyOption(name: "Backspace", code: Scancode.backspace), KeyOption(name: "Delete", code: Scancode.delete),
                KeyOption(name: "Insert", code: Scancode.insert), KeyOption(name: "PrtSc", code: Scancode.printScreen),
            ]),
            KeyGroup(title: "Punctuation", keys: [
                KeyOption(name: "-", code: Scancode.minus), KeyOption(name: "=", code: Scancode.equals),
                KeyOption(name: "[", code: Scancode.leftBracket), KeyOption(name: "]", code: Scancode.rightBracket),
                KeyOption(name: "\\", code: Scancode.backslash), KeyOption(name: ";", code: Scancode.semicolon),
                KeyOption(name: "'", code: Scancode.quote), KeyOption(name: "`", code: Scancode.grave),
                KeyOption(name: ",", code: Scancode.comma), KeyOption(name: ".", code: Scancode.period),
                KeyOption(name: "/", code: Scancode.slash),
            ]),
        ]
    }()

    private static let keyNames: [UInt32: String] = {
        var names: [UInt32: String] = [:]
        for group in keyGroups {
            for option in group.keys { names[option.code] = option.name }
        }
        return names
    }()

    static func keyName(_ code: UInt32) -> String {
        keyNames[code] ?? "Key \(code)"
    }

    /// Useful ones offered in the editor, each added with one tap.
    static let suggestions: [KeyShortcut] = [
        KeyShortcut(name: "Close window", modifiers: [Scancode.lalt], key: Scancode.function(4)),
        KeyShortcut(name: "Clipboard history", modifiers: [Scancode.lwin], key: 0x2F),               // Win+V
        KeyShortcut(name: "Reopen tab", modifiers: [Scancode.lctrl, Scancode.lshift], key: 0x14),    // Ctrl+Shift+T
        KeyShortcut(name: "Rename", modifiers: [], key: Scancode.function(2)),
        KeyShortcut(name: "Emoji", modifiers: [Scancode.lwin], key: Scancode.period),
    ]
}

/// Persists My shortcuts as JSON in `UserDefaults`. One store for the whole app, so the editor,
/// the session's ⋯ menu and the key strip all see the same list.
@MainActor
final class KeyShortcutStore: ObservableObject {
    static let shared = KeyShortcutStore()
    static let storageKey = "keyShortcuts"

    @Published private(set) var shortcuts: [KeyShortcut] = []

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([KeyShortcut].self, from: data) {
            shortcuts = saved
        }
    }

    /// Adds a new shortcut at the end, or replaces the one with the same id.
    func save(_ shortcut: KeyShortcut) {
        var s = shortcut
        s.name = s.displayName
        s.modifiers = KeyShortcut.ordered(s.modifiers)
        if let i = shortcuts.firstIndex(where: { $0.id == s.id }) {
            shortcuts[i] = s
        } else {
            shortcuts.append(s)
        }
        persist()
    }

    func remove(atOffsets offsets: IndexSet) {
        shortcuts.remove(atOffsets: offsets)
        persist()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        shortcuts.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(shortcuts) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
