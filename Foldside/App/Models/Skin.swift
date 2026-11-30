import SwiftUI
import UIKit

/// The look of the laptop layout: lid, keyboard deck, keys and trackpad.
enum Skin: String, CaseIterable, Identifiable {
    case charcoal
    case graphite
    case silver
    case retro

    static let storageKey = "laptop.skin"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .charcoal: "Charcoal"
        case .graphite: "Graphite"
        case .silver: "Silver"
        case .retro: "Retro"
        }
    }

    var palette: SkinPalette {
        switch self {
        case .charcoal:
            // Dark case and keycaps with light legends and pastel accent keys.
            SkinPalette(lid: .rgb(0x2E2F31), lidEdge: .rgb(0x47494C), bezel: .rgb(0x09090A),
                        deckTop: .rgb(0x2A2B2D), deckBottom: .rgb(0x1F2021), well: .rgb(0x1A1B1C),
                        caseEdge: .rgb(0x3C3D40),
                        key: .rgb(0x3A3B3E), keyTop: .rgb(0x434448), keySide: .rgb(0x232426),
                        keyPressed: .rgb(0x4B4C50),
                        legend: .rgb(0xD8D8D8), legendDim: .rgb(0x9C9C9E),
                        trackpad: .rgb(0x333437), trackpadEdge: UIColor(white: 1, alpha: 0.08),
                        latched: .rgb(0x8FD8C5), hinge: .rgb(0x161718),
                        accentMint: .rgb(0x8FD8C5), accentYellow: .rgb(0xF1D178), accentRed: .rgb(0xE9705C),
                        knob: .rgb(0x161718), knobCap: .rgb(0xE8704F))
        case .graphite:
            SkinPalette(lid: .rgb(0x2C2E33), lidEdge: .rgb(0x45484F), bezel: .rgb(0x08090B),
                        deckTop: .rgb(0x3B3E44), deckBottom: .rgb(0x2E3035), well: .rgb(0x1F2125),
                        caseEdge: .rgb(0x4A4D54),
                        key: .rgb(0x15161A), keyTop: .rgb(0x1C1D22), keySide: .rgb(0x050506),
                        keyPressed: .rgb(0x34373E),
                        legend: UIColor(white: 0.92, alpha: 1), legendDim: UIColor(white: 0.62, alpha: 1),
                        trackpad: .rgb(0x45484F), trackpadEdge: UIColor(white: 1, alpha: 0.12),
                        latched: .rgb(0x5AC8FA), hinge: .rgb(0x1A1B1E),
                        accentMint: .rgb(0x6FC9B5), accentYellow: .rgb(0xE8C766), accentRed: .rgb(0xE06A57),
                        knob: .rgb(0x0E0F11), knobCap: .rgb(0xE06A57))
        case .silver:
            SkinPalette(lid: .rgb(0xC8CBD0), lidEdge: .rgb(0xE4E6E9), bezel: .rgb(0x0E0F12),
                        deckTop: .rgb(0xDADDE1), deckBottom: .rgb(0xC9CCD1), well: .rgb(0xB8BBC1),
                        caseEdge: .rgb(0xA9ACB2),
                        key: .rgb(0xF2F2F4), keyTop: .rgb(0xFBFBFC), keySide: .rgb(0xA4A8AF),
                        keyPressed: .rgb(0xD3D6DB),
                        legend: .rgb(0x1E1F22), legendDim: .rgb(0x6B6F76),
                        trackpad: .rgb(0xC3C6CB), trackpadEdge: UIColor(white: 0, alpha: 0.1),
                        latched: .rgb(0x0A84FF), hinge: .rgb(0x9A9DA3),
                        accentMint: .rgb(0x9ADBC9), accentYellow: .rgb(0xF4D98A), accentRed: .rgb(0xEC8371),
                        knob: .rgb(0x2A2B2E), knobCap: .rgb(0xEC8371))
        case .retro:
            SkinPalette(lid: .rgb(0xD8CDB2), lidEdge: .rgb(0xE9E0CA), bezel: .rgb(0x2B2722),
                        deckTop: .rgb(0xE4DAC2), deckBottom: .rgb(0xD5CAAF), well: .rgb(0xBFB399),
                        caseEdge: .rgb(0xA99D82),
                        key: .rgb(0xEAE1CB), keyTop: .rgb(0xF3ECDA), keySide: .rgb(0x9C8F73),
                        keyPressed: .rgb(0xD9CDB2),
                        legend: .rgb(0x4A3A28), legendDim: .rgb(0x8A7A62),
                        trackpad: .rgb(0xCDC1A5), trackpadEdge: UIColor(red: 0.35, green: 0.27, blue: 0.17, alpha: 0.18),
                        latched: .rgb(0xC0602C), hinge: .rgb(0x9F9479),
                        accentMint: .rgb(0x86B8A0), accentYellow: .rgb(0xE2B85A), accentRed: .rgb(0xC0602C),
                        knob: .rgb(0x4A3A28), knobCap: .rgb(0xC0602C))
        }
    }

    static var current: Skin {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Skin.init(rawValue:)) ?? .charcoal
    }
}

struct SkinPalette {
    var lid: UIColor
    var lidEdge: UIColor
    var bezel: UIColor
    var deckTop: UIColor
    var deckBottom: UIColor
    /// The keyboard plate the keys sit in.
    var well: UIColor
    var caseEdge: UIColor
    var key: UIColor
    var keyTop: UIColor
    /// The sculpted sides of a keycap, seen below its face.
    var keySide: UIColor
    var keyPressed: UIColor
    var legend: UIColor
    var legendDim: UIColor
    var trackpad: UIColor
    var trackpadEdge: UIColor
    /// Highlight for latched modifier keys.
    var latched: UIColor
    var hinge: UIColor
    var accentMint: UIColor
    var accentYellow: UIColor
    var accentRed: UIColor
    var knob: UIColor
    var knobCap: UIColor
}

extension UIColor {
    static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// The same color with its brightness scaled by `1 - amount` (negative amounts lighten).
    func darker(_ amount: CGFloat) -> UIColor {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getHue(&h, saturation: &s, brightness: &b, alpha: &a) else { return self }
        return UIColor(hue: h, saturation: s, brightness: min(1, max(0, b * (1 - amount))), alpha: a)
    }
}
