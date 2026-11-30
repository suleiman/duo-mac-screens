import SwiftUI

/// Geometry of the laptop layout: the lid above the split and the deck below it.
/// The desktop itself is placed by `SessionScreen` inside `screenRect`, so the same
/// desktop view is kept when switching between layouts.
struct LaptopGeometry {
    let size: CGSize
    let split: CGFloat

    var bezelSide: CGFloat { max(8, size.width * 0.022) }
    var bezelTop: CGFloat { max(14, size.width * 0.036) }
    var bezelBottom: CGFloat { max(10, size.width * 0.026) }

    /// The visible screen inside the lid's bezel.
    var screenRect: CGRect {
        CGRect(x: bezelSide, y: bezelTop,
               width: size.width - bezelSide * 2,
               height: max(0, split - bezelTop - bezelBottom))
    }

    var deckHeight: CGFloat { size.height - split }

    /// The PC's picture inside the lid: full width, at the stream's aspect ratio, resting on
    /// the bottom of the screen like a real display. The band left above it holds the controls.
    func pictureRect(remote: CGSize) -> CGRect {
        let s = screenRect
        guard remote.width > 0, remote.height > 0 else { return s }
        let h = min(s.height, (s.width * remote.height / remote.width).rounded())
        return CGRect(x: s.minX, y: s.maxY - h, width: s.width, height: h)
    }

    /// Where the session controls go: the band above the picture when there is room,
    /// otherwise over the picture itself.
    func dockRect(remote: CGSize) -> CGRect {
        let s = screenRect
        let picture = pictureRect(remote: remote)
        let band = CGRect(x: s.minX, y: s.minY, width: s.width, height: picture.minY - s.minY)
        return band.height >= 48 ? band : picture
    }
}

/// Everything around the desktop in laptop layout: the lid with its bezel and camera,
/// and the deck with the keyboard, trackpad and palm rests.
struct LaptopChrome: View {
    @ObservedObject var controller: SessionController
    let geometry: LaptopGeometry
    let skin: Skin

    var body: some View {
        let p = skin.palette
        VStack(spacing: 0) {
            lid(p).frame(height: geometry.split)
            deck(p).frame(height: geometry.deckHeight)
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
    }

    private func lid(_ p: SkinPalette) -> some View {
        let screen = geometry.screenRect
        return ZStack(alignment: .topLeading) {
            UnevenRoundedRectangle(cornerRadii: .init(topLeading: 26, bottomLeading: 6, bottomTrailing: 6, topTrailing: 26),
                                   style: .continuous)
                .fill(Color(p.lid))
                .overlay(
                    UnevenRoundedRectangle(cornerRadii: .init(topLeading: 26, bottomLeading: 6, bottomTrailing: 6, topTrailing: 26),
                                           style: .continuous)
                        .stroke(Color(p.lidEdge), lineWidth: 1.5)
                )
            // Glass around the picture, as on a laptop display.
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(p.bezel))
                .frame(width: geometry.size.width - 6, height: max(0, geometry.split - 6))
                .offset(x: 3, y: 3)
            Circle()
                .fill(Color.black)
                .overlay(Circle().fill(Color(white: 0.22)).padding(1.5))
                .frame(width: 6, height: 6)
                .offset(x: geometry.size.width / 2 - 3, y: max(4, (screen.minY - 6) / 2))
        }
    }

    private func deck(_ p: SkinPalette) -> some View {
        let h = geometry.deckHeight
        let w = geometry.size.width
        let side = max(8, w * 0.025)
        let hingeH: CGFloat = 7
        let keyboardW = w - side * 2
        let keyboardH = min(LaptopKeyboardView.preferredHeight(forWidth: keyboardW), (h - hingeH) * 0.74)
        return VStack(spacing: 0) {
            // Hinge
            LinearGradient(colors: [Color(p.hinge), Color(p.deckTop)], startPoint: .top, endPoint: .bottom)
                .frame(height: hingeH)
            LaptopKeyboardRepresentable(input: controller.input, skin: skin)
                .frame(width: keyboardW, height: keyboardH)
                .padding(.top, side * 0.6)
            trackpad(p, width: w, side: side)
                .padding(.vertical, side * 0.8)
        }
        .frame(width: w, height: h, alignment: .top)
        .background(
            LinearGradient(colors: [Color(p.deckTop), Color(p.deckBottom)], startPoint: .top, endPoint: .bottom)
        )
        .clipShape(UnevenRoundedRectangle(cornerRadii: .init(topLeading: 6, bottomLeading: 26, bottomTrailing: 26, topTrailing: 6),
                                          style: .continuous))
    }

    private func trackpad(_ p: SkinPalette, width w: CGFloat, side: CGFloat) -> some View {
        TrackpadSurfaceRepresentable(controller: controller)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(p.trackpad))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color(p.trackpadEdge), lineWidth: 1)
                    )
            )
            .frame(width: w * 0.46)
            .frame(maxHeight: .infinity)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Trackpad")
    }
}
