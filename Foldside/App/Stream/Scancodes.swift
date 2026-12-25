import UIKit

/// PC/AT set-1 scancodes (the app's internal key codes). Bit 0x100 marks "extended" (E0) keys.
/// They are translated to Windows virtual-key codes for GameStream in `VirtualKeys.swift`.
enum Scancode {
    static let escape: UInt32 = 0x01
    static let backspace: UInt32 = 0x0E
    static let tab: UInt32 = 0x0F
    static let enter: UInt32 = 0x1C
    static let space: UInt32 = 0x39
    static let lctrl: UInt32 = 0x1D
    static let lshift: UInt32 = 0x2A
    static let lalt: UInt32 = 0x38
    static let lwin: UInt32 = 0x15B
    static let rctrl: UInt32 = 0x11D
    static let ralt: UInt32 = 0x138
    static let rshift: UInt32 = 0x36
    static let rwin: UInt32 = 0x15C
    static let menu: UInt32 = 0x15D
    static let capsLock: UInt32 = 0x3A
    static let insert: UInt32 = 0x152
    static let delete: UInt32 = 0x153
    static let home: UInt32 = 0x147
    static let end: UInt32 = 0x14F
    static let pageUp: UInt32 = 0x149
    static let pageDown: UInt32 = 0x151
    static let up: UInt32 = 0x148
    static let down: UInt32 = 0x150
    static let left: UInt32 = 0x14B
    static let right: UInt32 = 0x14D
    static let printScreen: UInt32 = 0x137
    static let pause: UInt32 = 0x146
    static let volumeMute: UInt32 = 0x120
    static let volumeDown: UInt32 = 0x12E
    static let volumeUp: UInt32 = 0x130
    static let numLock: UInt32 = 0x45
    // Punctuation keys (US layout), for the shortcut key picker.
    static let minus: UInt32 = 0x0C
    static let equals: UInt32 = 0x0D
    static let leftBracket: UInt32 = 0x1A
    static let rightBracket: UInt32 = 0x1B
    static let backslash: UInt32 = 0x2B
    static let semicolon: UInt32 = 0x27
    static let quote: UInt32 = 0x28
    static let grave: UInt32 = 0x29
    static let comma: UInt32 = 0x33
    static let period: UInt32 = 0x34
    static let slash: UInt32 = 0x35

    static func function(_ n: Int) -> UInt32 {
        switch n {
        case 1...10: return UInt32(0x3B + n - 1)
        case 11: return 0x57
        case 12: return 0x58
        default: return 0
        }
    }

    /// USB HID keyboard usage (UIKeyboardHIDUsage.rawValue) → scancode.
    static func fromHID(_ usage: Int) -> UInt32? {
        hidTable[usage]
    }

    private static let hidTable: [Int: UInt32] = {
        var t: [Int: UInt32] = [:]
        // Letters a–z (HID 0x04–0x1D)
        let letters: [UInt32] = [0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
                                 0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C]
        for (i, sc) in letters.enumerated() { t[0x04 + i] = sc }
        // 1–9, 0 (HID 0x1E–0x27) → 0x02–0x0B
        for i in 0..<10 { t[0x1E + i] = UInt32(0x02 + i) }
        t[0x28] = enter; t[0x29] = escape; t[0x2A] = backspace; t[0x2B] = tab; t[0x2C] = space
        t[0x2D] = 0x0C; t[0x2E] = 0x0D; t[0x2F] = 0x1A; t[0x30] = 0x1B; t[0x31] = 0x2B
        t[0x32] = 0x2B; t[0x33] = 0x27; t[0x34] = 0x28; t[0x35] = 0x29; t[0x36] = 0x33
        t[0x37] = 0x34; t[0x38] = 0x35; t[0x39] = capsLock
        for i in 0..<10 { t[0x3A + i] = UInt32(0x3B + i) } // F1–F10
        t[0x44] = 0x57; t[0x45] = 0x58                      // F11, F12
        t[0x46] = printScreen; t[0x47] = 0x46; t[0x48] = pause
        t[0x49] = insert; t[0x4A] = home; t[0x4B] = pageUp; t[0x4C] = delete
        t[0x4D] = end; t[0x4E] = pageDown
        t[0x4F] = right; t[0x50] = left; t[0x51] = down; t[0x52] = up
        t[0x53] = 0x45                                      // Num Lock
        t[0x54] = 0x135; t[0x55] = 0x37; t[0x56] = 0x4A; t[0x57] = 0x4E; t[0x58] = 0x11C
        let keypad: [UInt32] = [0x4F, 0x50, 0x51, 0x4B, 0x4C, 0x4D, 0x47, 0x48, 0x49, 0x52]
        for (i, sc) in keypad.enumerated() { t[0x59 + i] = sc }  // KP1…KP9, KP0
        t[0x63] = 0x53                                      // KP .
        t[0x64] = 0x56                                      // non-US \
        t[0x65] = menu
        t[0x67] = 0x59                                      // KP =
        // International keys (JIS/Korean)
        t[0x87] = 0x73; t[0x88] = 0x70; t[0x89] = 0x7D; t[0x8A] = 0x79; t[0x8B] = 0x7B
        t[0x90] = 0x1F2; t[0x91] = 0x1F1
        // Modifiers
        t[0xE0] = lctrl; t[0xE1] = lshift; t[0xE2] = lalt; t[0xE3] = lwin
        t[0xE4] = rctrl; t[0xE5] = rshift; t[0xE6] = ralt; t[0xE7] = rwin
        return t
    }()

    /// For combos typed on the software keyboard while a modifier is latched
    /// (Ctrl+C etc.), Windows needs real scancodes, not Unicode. US layout.
    static func fromCharacter(_ c: Character) -> (code: UInt32, shift: Bool)? {
        guard let scalar = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return nil }
        let ch = Character(scalar)
        if let lower = ch.lowercased().first, lower.isLetter, lower.isASCII,
           let v = lower.asciiValue {
            return (hidTable[0x04 + Int(v - 97)]!, ch.isUppercase)
        }
        return symbolTable[ch]
    }

    private static let symbolTable: [Character: (code: UInt32, shift: Bool)] = [
        "1": (0x02, false), "2": (0x03, false), "3": (0x04, false), "4": (0x05, false),
        "5": (0x06, false), "6": (0x07, false), "7": (0x08, false), "8": (0x09, false),
        "9": (0x0A, false), "0": (0x0B, false),
        "!": (0x02, true), "@": (0x03, true), "#": (0x04, true), "$": (0x05, true),
        "%": (0x06, true), "^": (0x07, true), "&": (0x08, true), "*": (0x09, true),
        "(": (0x0A, true), ")": (0x0B, true),
        "-": (0x0C, false), "_": (0x0C, true), "=": (0x0D, false), "+": (0x0D, true),
        "[": (0x1A, false), "{": (0x1A, true), "]": (0x1B, false), "}": (0x1B, true),
        "\\": (0x2B, false), "|": (0x2B, true), ";": (0x27, false), ":": (0x27, true),
        "'": (0x28, false), "\"": (0x28, true), "`": (0x29, false), "~": (0x29, true),
        ",": (0x33, false), "<": (0x33, true), ".": (0x34, false), ">": (0x34, true),
        "/": (0x35, false), "?": (0x35, true), " ": (0x39, false), "\n": (0x1C, false),
        "\t": (0x0F, false),
    ]
}
