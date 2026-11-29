import Foundation

/// GameStream sends Windows virtual-key codes. The app works in set-1 scancodes
/// (see `Scancode`), so this table translates them.
enum VirtualKey {
    static func from(scancode sc: UInt32) -> UInt16? { table[sc] }

    static let shift: UInt16 = 0x10, control: UInt16 = 0x11, menu: UInt16 = 0x12
    static let lshift: UInt16 = 0xA0, rshift: UInt16 = 0xA1
    static let lcontrol: UInt16 = 0xA2, rcontrol: UInt16 = 0xA3
    static let lmenu: UInt16 = 0xA4, rmenu: UInt16 = 0xA5
    static let lwin: UInt16 = 0x5B, rwin: UInt16 = 0x5C
    static let delete: UInt16 = 0x2E

    private static let table: [UInt32: UInt16] = {
        var t: [UInt32: UInt16] = [:]
        t[0x01] = 0x1B // Esc
        // Number row 1…9, 0
        for i in 0..<9 { t[UInt32(0x02 + i)] = UInt16(0x31 + i) }
        t[0x0B] = 0x30
        t[0x0C] = 0xBD; t[0x0D] = 0xBB // - =
        t[0x0E] = 0x08; t[0x0F] = 0x09 // Backspace, Tab
        let rowQ: [UInt16] = [0x51, 0x57, 0x45, 0x52, 0x54, 0x59, 0x55, 0x49, 0x4F, 0x50] // QWERTYUIOP
        for (i, vk) in rowQ.enumerated() { t[UInt32(0x10 + i)] = vk }
        t[0x1A] = 0xDB; t[0x1B] = 0xDD // [ ]
        t[0x1C] = 0x0D                 // Enter
        t[0x1D] = lcontrol
        let rowA: [UInt16] = [0x41, 0x53, 0x44, 0x46, 0x47, 0x48, 0x4A, 0x4B, 0x4C] // ASDFGHJKL
        for (i, vk) in rowA.enumerated() { t[UInt32(0x1E + i)] = vk }
        t[0x27] = 0xBA; t[0x28] = 0xDE; t[0x29] = 0xC0 // ; ' `
        t[0x2A] = lshift
        t[0x2B] = 0xDC // backslash
        let rowZ: [UInt16] = [0x5A, 0x58, 0x43, 0x56, 0x42, 0x4E, 0x4D] // ZXCVBNM
        for (i, vk) in rowZ.enumerated() { t[UInt32(0x2C + i)] = vk }
        t[0x33] = 0xBC; t[0x34] = 0xBE; t[0x35] = 0xBF // , . /
        t[0x36] = rshift
        t[0x37] = 0x6A // keypad *
        t[0x38] = lmenu
        t[0x39] = 0x20 // Space
        t[0x3A] = 0x14 // Caps Lock
        for i in 0..<10 { t[UInt32(0x3B + i)] = UInt16(0x70 + i) } // F1–F10
        t[0x45] = 0x90; t[0x46] = 0x91 // Num Lock, Scroll Lock
        t[0x47] = 0x67; t[0x48] = 0x68; t[0x49] = 0x69; t[0x4A] = 0x6D // KP 7 8 9 -
        t[0x4B] = 0x64; t[0x4C] = 0x65; t[0x4D] = 0x66; t[0x4E] = 0x6B // KP 4 5 6 +
        t[0x4F] = 0x61; t[0x50] = 0x62; t[0x51] = 0x63                 // KP 1 2 3
        t[0x52] = 0x60; t[0x53] = 0x6E                                 // KP 0 .
        t[0x56] = 0xE2                 // non-US backslash
        t[0x57] = 0x7A; t[0x58] = 0x7B // F11, F12
        t[0x70] = 0x15                 // Kana
        t[0x73] = 0xC1                 // Ro
        t[0x79] = 0x1C; t[0x7B] = 0x1D // Convert, Non-convert
        t[0x7D] = 0xDC                 // Yen
        t[0x1F1] = 0x19; t[0x1F2] = 0x15 // Hanja, Hangul
        // Extended (E0) keys
        t[0x11C] = 0x0D                // keypad Enter
        t[0x11D] = rcontrol
        t[0x135] = 0x6F                // keypad /
        t[0x137] = 0x2C                // Print Screen
        t[0x138] = rmenu
        t[0x146] = 0x13                // Pause
        t[0x147] = 0x24; t[0x148] = 0x26; t[0x149] = 0x21 // Home Up PgUp
        t[0x14B] = 0x25; t[0x14D] = 0x27                  // Left Right
        t[0x14F] = 0x23; t[0x150] = 0x28; t[0x151] = 0x22 // End Down PgDn
        t[0x152] = 0x2D; t[0x153] = delete                // Insert Delete
        t[0x15B] = lwin; t[0x15C] = rwin; t[0x15D] = 0x5D // Win, Menu
        return t
    }()
}
