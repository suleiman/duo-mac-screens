import SwiftUI

/// What the cover screen of a closed iPhone Duo shows during a session: the back of a
/// closed laptop lid with a glowing emblem. The session keeps running underneath, so
/// opening the phone goes straight back to the laptop.
struct LidBackView: View {
    let skin: Skin
    let computerName: String
    let status: String
    let onClose: () -> Void

    @State private var glow = false

    var body: some View {
        let p = skin.palette
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                // Lid surface with a soft diagonal sheen, edge to edge.
                LinearGradient(colors: [Color(p.lidEdge), Color(p.lid), Color(p.lid).opacity(0.92), Color(p.lidEdge).opacity(0.85)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                LinearGradient(colors: [.white.opacity(0), .white.opacity(0.10), .white.opacity(0)],
                               startPoint: UnitPoint(x: 0.1, y: 0.25), endPoint: UnitPoint(x: 0.9, y: 0.75))
                    .blendMode(.screen)

                FoldEmblem()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: side * 0.022, lineCap: .round))
                    .frame(width: side * 0.3, height: side * 0.3)
                    .shadow(color: .white.opacity(glow ? 0.9 : 0.55), radius: side * (glow ? 0.05 : 0.03))
                    .shadow(color: Color(p.latched).opacity(0.35), radius: side * 0.09)

                VStack(spacing: 6) {
                    Spacer()
                    Text(computerName)
                        .font(.system(size: max(13, side * 0.036), weight: .semibold))
                        .foregroundStyle(Color(p.legendDim).opacity(0.9))
                    Text(status)
                        .font(.system(size: max(11, side * 0.028)))
                        .foregroundStyle(Color(p.legendDim).opacity(0.7))
                    Button("Disconnect", action: onClose)
                        .font(.system(size: max(11, side * 0.028), weight: .medium))
                        .foregroundStyle(Color(p.legendDim))
                        .padding(.top, 10)
                }
                .padding(.bottom, max(28, geo.size.height * 0.07))
            }
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) { glow = true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Laptop closed. Open the phone to use \(computerName).")
    }
}

/// Foldside's emblem: a ring folded along a hinge line.
private struct FoldEmblem: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(rect.width, rect.height) / 2
        let c = CGPoint(x: rect.midX, y: rect.midY)
        p.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        p.move(to: CGPoint(x: c.x - r * 0.62, y: c.y))
        p.addLine(to: CGPoint(x: c.x + r * 0.62, y: c.y))
        let a0 = Angle.degrees(200), inner = r * 0.42
        p.move(to: CGPoint(x: c.x + inner * cos(a0.radians), y: c.y + inner * sin(a0.radians)))
        p.addArc(center: c, radius: inner, startAngle: a0, endAngle: .degrees(340), clockwise: false)
        return p
    }
}
