import SwiftUI
import UIKit

/// The look of the laptop layout: lid, keyboard deck, keys and trackpad.
enum Skin: String, CaseIterable, Identifiable {
    case graphite
    case silver
    case retro

    static let storageKey = "laptop.skin"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .graphite: "Graphite"
        case .silver: "Silver"
        case .retro: "Retro"
        }
    }

    var palette: SkinPalette {
        switch self {
        case .graphite:
            SkinPalette(lid: .rgb(0x2C2E33), lidEdge: .rgb(0x45484F), bezel: .rgb(0x08090B),
                        deckTop: .rgb(0x3B3E44), deckBottom: .rgb(0x2E3035), well: .rgb(0x1F2125),
                        key: .rgb(0x15161A), keyEdge: .rgb(0x050506), keyPressed: .rgb(0x34373E),
                        legend: UIColor(white: 0.92, alpha: 1), legendDim: UIColor(white: 0.62, alpha: 1),
                        trackpad: .rgb(0x45484F), trackpadEdge: UIColor(white: 1, alpha: 0.12),
                        latched: .rgb(0x5AC8FA), hinge: .rgb(0x1A1B1E))
        case .silver:
            SkinPalette(lid: .rgb(0xC8CBD0), lidEdge: .rgb(0xE4E6E9), bezel: .rgb(0x0E0F12),
                        deckTop: .rgb(0xDADDE1), deckBottom: .rgb(0xC9CCD1), well: .rgb(0xB8BBC1),
                        key: .rgb(0xF8F8F9), keyEdge: .rgb(0x9DA1A8), keyPressed: .rgb(0xD3D6DB),
                        legend: .rgb(0x1E1F22), legendDim: .rgb(0x6B6F76),
                        trackpad: .rgb(0xC3C6CB), trackpadEdge: UIColor(white: 0, alpha: 0.1),
                        latched: .rgb(0x0A84FF), hinge: .rgb(0x9A9DA3))
        case .retro:
            SkinPalette(lid: .rgb(0xD8CDB2), lidEdge: .rgb(0xE9E0CA), bezel: .rgb(0x2B2722),
                        deckTop: .rgb(0xE4DAC2), deckBottom: .rgb(0xD5CAAF), well: .rgb(0xBFB399),
                        key: .rgb(0xF0E8D4), keyEdge: .rgb(0x9C8F73), keyPressed: .rgb(0xD9CDB2),
                        legend: .rgb(0x4A3A28), legendDim: .rgb(0x8A7A62),
                        trackpad: .rgb(0xCDC1A5), trackpadEdge: UIColor(red: 0.35, green: 0.27, blue: 0.17, alpha: 0.18),
                        latched: .rgb(0xC0602C), hinge: .rgb(0x9F9479))
        }
    }

    static var current: Skin {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Skin.init(rawValue:)) ?? .graphite
    }
}

struct SkinPalette {
    var lid: UIColor
    var lidEdge: UIColor
    var bezel: UIColor
    var deckTop: UIColor
    var deckBottom: UIColor
    /// Recessed area the keys sit in.
    var well: UIColor
    var key: UIColor
    var keyEdge: UIColor
    var keyPressed: UIColor
    var legend: UIColor
    var legendDim: UIColor
    var trackpad: UIColor
    var trackpadEdge: UIColor
    /// Highlight for latched modifier keys.
    var latched: UIColor
    var hinge: UIColor
}

extension UIColor {
    static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
