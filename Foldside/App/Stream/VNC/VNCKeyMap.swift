import Foundation

/// Translates the app's internal PC/AT set-1 scancodes (see `Scancode`) to the X11 keysyms the
/// RFB/VNC KeyEvent message carries. This is the Screen Sharing counterpart to `VirtualKey`,
/// which does the same job for Moonlight's Windows virtual-key codes — the shared input layer
/// keeps emitting scancodes and each backend maps them its own way.
///
/// The Mac modifier mapping lives here, in one place: the app's **Win** key (Scancode.lwin/rwin)
/// becomes macOS **Command** (X11 Super), and **Alt** (Scancode.lalt/ralt) becomes macOS
/// **Option** (X11 Alt). So a hardware ⌘C from the phone, sent as Win+C, arrives as Command+C.
enum VNCKeyMap {
    /// The X11 keysym for a scancode, or `nil` if there's no sensible mapping (then it's dropped).
    static func keysym(for scancode: UInt32) -> UInt32? { table[scancode] }

    /// The keysym for a single Unicode scalar typed as text (the `type(_:)` path). Latin-1 maps
    /// 1:1; anything above U+00FF uses the X11 "Unicode keysym" range. Newlines and tabs become
    /// the Return and Tab keysyms so they act like the keys, not literal control characters.
    static func keysym(for scalar: Unicode.Scalar) -> UInt32 {
        switch scalar {
        case "\n", "\r": return 0xFF0D            // Return
        case "\t": return 0xFF09                  // Tab
        default: break
        }
        let v = scalar.value
        if v <= 0xFF { return v }                 // Latin-1 keysyms equal the codepoint
        return 0x0100_0000 + v                    // X11 Unicode keysym range
    }

    private static let table: [UInt32: UInt32] = {
        var t: [UInt32: UInt32] = [:]
        t[0x01] = 0xFF1B                                   // Escape
        let digits: [UInt32] = [0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x30]
        for (i, k) in digits.enumerated() { t[UInt32(0x02 + i)] = k } // 1…9 0
        t[0x0C] = 0x2D; t[0x0D] = 0x3D                     // - =
        t[0x0E] = 0xFF08; t[0x0F] = 0xFF09                 // Backspace, Tab
        let rowQ: [UInt32] = [0x71, 0x77, 0x65, 0x72, 0x74, 0x79, 0x75, 0x69, 0x6F, 0x70] // qwertyuiop
        for (i, k) in rowQ.enumerated() { t[UInt32(0x10 + i)] = k }
        t[0x1A] = 0x5B; t[0x1B] = 0x5D                     // [ ]
        t[0x1C] = 0xFF0D                                   // Enter
        t[0x1D] = 0xFFE3                                   // Control_L
        let rowA: [UInt32] = [0x61, 0x73, 0x64, 0x66, 0x67, 0x68, 0x6A, 0x6B, 0x6C] // asdfghjkl
        for (i, k) in rowA.enumerated() { t[UInt32(0x1E + i)] = k }
        t[0x27] = 0x3B; t[0x28] = 0x27; t[0x29] = 0x60     // ; ' `
        t[0x2A] = 0xFFE1                                   // Shift_L
        t[0x2B] = 0x5C                                     // backslash
        let rowZ: [UInt32] = [0x7A, 0x78, 0x63, 0x76, 0x62, 0x6E, 0x6D] // zxcvbnm
        for (i, k) in rowZ.enumerated() { t[UInt32(0x2C + i)] = k }
        t[0x33] = 0x2C; t[0x34] = 0x2E; t[0x35] = 0x2F     // , . /
        t[0x36] = 0xFFE2                                   // Shift_R
        t[0x37] = 0xFFAA                                   // KP_Multiply
        t[0x38] = 0xFFE9                                   // Alt_L  → Option
        t[0x39] = 0x20                                     // Space
        t[0x3A] = 0xFFE5                                   // Caps_Lock
        for i in 0..<10 { t[UInt32(0x3B + i)] = UInt32(0xFFBE + i) } // F1…F10
        t[0x45] = 0xFF7F                                   // Num_Lock
        t[0x46] = 0xFF14                                   // Scroll_Lock
        t[0x57] = 0xFFC8; t[0x58] = 0xFFC9                 // F11, F12
        // Keypad (non-extended set-1 scancodes).
        t[0x47] = 0xFFB7; t[0x48] = 0xFFB8; t[0x49] = 0xFFB9; t[0x4A] = 0xFFAD // KP 7 8 9 -
        t[0x4B] = 0xFFB4; t[0x4C] = 0xFFB5; t[0x4D] = 0xFFB6; t[0x4E] = 0xFFAB // KP 4 5 6 +
        t[0x4F] = 0xFFB1; t[0x50] = 0xFFB2; t[0x51] = 0xFFB3                   // KP 1 2 3
        t[0x52] = 0xFFB0; t[0x53] = 0xFFAE                                     // KP 0 .
        // Extended (E0) keys.
        t[0x11C] = 0xFF8D                                  // KP_Enter
        t[0x11D] = 0xFFE4                                  // Control_R
        t[0x120] = 0x1008_FF12; t[0x12E] = 0x1008_FF11; t[0x130] = 0x1008_FF13 // mute, vol-, vol+
        t[0x135] = 0xFFAF                                  // KP_Divide
        t[0x137] = 0xFF61                                  // Print
        t[0x138] = 0xFFEA                                  // Alt_R → Option
        t[0x146] = 0xFF13                                  // Pause
        t[0x147] = 0xFF50; t[0x148] = 0xFF52; t[0x149] = 0xFF55 // Home, Up, Page_Up
        t[0x14B] = 0xFF51; t[0x14D] = 0xFF53                    // Left, Right
        t[0x14F] = 0xFF57; t[0x150] = 0xFF54; t[0x151] = 0xFF56 // End, Down, Page_Down
        t[0x152] = 0xFF63; t[0x153] = 0xFFFF                    // Insert, Delete
        t[0x15B] = 0xFFEB; t[0x15C] = 0xFFEC                    // Win → Super_L/R (Command)
        t[0x15D] = 0xFF67                                       // Menu
        return t
    }()
}
