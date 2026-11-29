import SwiftUI

struct SessionScreen: View {
    @StateObject private var controller: SessionController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showGestureHelp = false

    init(connection: Connection, store: ConnectionStore) {
        // Autoclosure: evaluated once for the lifetime of the screen.
        _controller = StateObject(wrappedValue: SessionController(connection: connection, store: store))
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                DesktopContainer(controller: controller)
                    .overlay {
                        PhaseOverlay(session: controller.session, controller: controller, onClose: close)
                    }

                if controller.layout == .laptop {
                    TrackpadDeck(controller: controller)
                        .frame(height: controller.deckHeight(for: geo.size))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay { ControlDock(controller: controller, showGestureHelp: $showGestureHelp, onClose: close) }
            .onAppear { controller.screenChanged(geo.size) }
            .onChange(of: geo.size) { _, size in controller.screenChanged(size) }
        }
        .background(Color(red: 0.04, green: 0.05, blue: 0.07))
        .ignoresSafeArea(.container)
        .ignoresSafeArea(.keyboard) // the desktop pans above the keyboard instead of shrinking
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in controller.scenePhaseChanged(phase) }
        .sheet(isPresented: $showGestureHelp) { GestureHelpView() }
        .overlay { CertificateOverlay(session: controller.session) }
    }

    private func close() {
        controller.disconnect()
        dismiss()
    }

}

private struct PhaseOverlay: View {
    @ObservedObject var session: RDPSession
    let controller: SessionController
    let onClose: () -> Void

    var body: some View {
        switch session.phase {
        case .idle, .connecting:
            StatusCard {
                ProgressView().controlSize(.large).tint(.white)
                Text("Connecting to \(controller.connection.displayName)…")
                    .font(.headline)
                Button("Cancel", role: .cancel, action: onClose)
                    .buttonStyle(.bordered)
            }
        case .connected:
            EmptyView()
        case .disconnected:
            StatusCard {
                Image(systemName: "pc").font(.system(size: 34))
                Text("Disconnected").font(.headline)
                HStack {
                    Button("Close", action: onClose).buttonStyle(.bordered)
                    Button("Reconnect") { controller.reconnect() }.buttonStyle(.borderedProminent)
                }
            }
        case let .failed(message):
            StatusCard {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32)).foregroundStyle(.yellow)
                Text("Couldn't connect").font(.headline)
                Text(message)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                HStack {
                    Button("Close", action: onClose).buttonStyle(.bordered)
                    Button("Try again") { controller.reconnect() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

}

private struct CertificateOverlay: View {
    @ObservedObject var session: RDPSession

    var body: some View {
        if let prompt = session.certificatePrompt {
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                CertificateCard(prompt: prompt)
                    .padding(20)
            }
            .transition(.opacity)
        }
    }
}

private struct StatusCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 14) { content }
            .padding(24)
            .foregroundStyle(.white)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .environment(\.colorScheme, .dark)
            .padding()
    }
}

struct CertificateCard: View {
    let prompt: CertificatePrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: prompt.changed ? "exclamationmark.shield.fill" : "checkmark.shield")
                    .font(.title2)
                    .foregroundStyle(prompt.changed ? .red : .orange)
                Text(prompt.changed ? "The PC's identity changed" : "Verify this PC")
                    .font(.title3.weight(.semibold))
            }
            Text(prompt.changed
                 ? "The certificate for \(prompt.host) is different from the one you trusted before. If you didn't reinstall Windows or change the PC's certificate, someone may be intercepting the connection."
                 : "Windows PCs use a self-signed certificate by default, so this prompt is normal the first time. Check the fingerprint matches if you're on an untrusted network.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                row("Host", "\(prompt.host):\(prompt.port)")
                row("Issued to", prompt.commonName.isEmpty ? prompt.subject : prompt.commonName)
                row("Issuer", prompt.issuer)
                row("Fingerprint", prompt.fingerprint, mono: true)
            }
            .padding(12)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(spacing: 8) {
                Button { prompt.trust() } label: {
                    Text(prompt.changed ? "Trust the new certificate" : "Trust and remember").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(prompt.changed ? .red : .accentColor)
                Button { prompt.trustOnce() } label: { Text("Connect once").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Button(role: .cancel) { prompt.reject() } label: { Text("Cancel").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderless)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(maxWidth: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func row(_ k: String, _ v: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            Text(v)
                .font(mono ? .caption.monospaced() : .caption)
                .textSelection(.enabled)
                .lineLimit(mono ? 3 : 2)
        }
    }
}

/// Hosts the UIKit DesktopView. The same view instance survives layout switches.
struct DesktopContainer: UIViewRepresentable {
    let controller: SessionController
    func makeUIView(context: Context) -> DesktopView { controller.desktopView }
    func updateUIView(_ uiView: DesktopView, context: Context) {}
}

struct GestureHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Touch mode — your finger is the mouse") {
                    help("hand.tap", "Tap", "Left click where you tap")
                    help("hand.tap", "Tap twice", "Double-click")
                    help("hand.point.up.left", "Touch and hold", "Right click")
                    help("hand.draw", "Drag", "Click and drag (select, move windows)")
                }
                Section("Trackpad mode — like a laptop trackpad") {
                    help("hand.draw", "Slide one finger", "Move the pointer")
                    help("hand.tap", "Tap", "Left click at the pointer")
                    help("hand.point.up.left", "Hold, then slide", "Drag")
                }
                Section("Everywhere") {
                    help("hand.tap", "Two-finger tap", "Right click")
                    help("arrow.up.and.down", "Two-finger drag", "Scroll")
                    help("arrow.up.left.and.arrow.down.right", "Pinch", "Zoom in and out")
                    help("hand.tap", "Two-finger double tap", "Zoom to 2× / back to fit")
                    help("arrow.up.and.down.and.arrow.left.and.right", "Three-finger drag", "Move around when zoomed")
                    help("keyboard", "Three-finger tap", "Show or hide the keyboard")
                }
                Section("On iPhone Duo") {
                    Label("Folding or unfolding resizes the Windows desktop to fit the 5.4″ cover or the 7.6″ inner screen.", systemImage: "iphone.gen3")
                    Label("Open it, turn it to portrait and bend it like a laptop: the desktop sits above the fold, the trackpad below.", systemImage: "laptopcomputer")
                    Label("Pick Full screen or Laptop for each way you hold the phone; Foldside remembers it.", systemImage: "rectangle.on.rectangle")
                }
            }
            .navigationTitle("Gestures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func help(_ symbol: String, _ gesture: String, _ effect: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).frame(width: 28).foregroundStyle(.tint)
            VStack(alignment: .leading) {
                Text(gesture).font(.body.weight(.medium))
                Text(effect).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
