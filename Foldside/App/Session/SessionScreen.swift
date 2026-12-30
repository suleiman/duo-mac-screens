import SwiftUI

struct SessionScreen: View {
    @StateObject private var controller: SessionController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showGestureHelp = false
    @State private var showShortcutEditor = false
    @State private var showPairing = false
    @State private var showLog = false
    @AppStorage(Skin.storageKey) private var skinRaw = Skin.charcoal.rawValue

    private var skin: Skin { Skin(rawValue: skinRaw) ?? .charcoal }
    private let store: ConnectionStore

    init(connection: Connection, store: ConnectionStore) {
        self.store = store
        // Autoclosure: evaluated once for the lifetime of the screen.
        _controller = StateObject(wrappedValue: SessionController(connection: connection, store: store))
    }

    var body: some View {
        GeometryReader { geo in
            let laptop = controller.layout == .laptop
            let lg = LaptopGeometry(size: geo.size, split: controller.laptopSplit(for: geo.size))
            let screen = laptop ? lg.pictureRect(remote: controller.remoteResolution)
                                : CGRect(origin: .zero, size: geo.size)
            let dockArea = laptop ? lg.dockRect(remote: controller.remoteResolution) : nil
            ZStack(alignment: .topLeading) {
                if laptop {
                    LaptopChrome(controller: controller, geometry: lg, skin: skin)
                        .transition(.opacity)
                }
                // Always the same view instance, only moved and resized between layouts.
                DesktopContainer(controller: controller)
                    .overlay {
                        PhaseOverlay(controller: controller, onClose: close,
                                     onPair: { showPairing = true }, onShowLog: { showLog = true })
                    }
                    .clipShape(RoundedRectangle(cornerRadius: laptop ? 4 : 0, style: .continuous))
                    .frame(width: screen.width, height: screen.height)
                    .padding(.leading, screen.minX)
                    .padding(.top, screen.minY)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .overlay {
                ControlDock(controller: controller, showGestureHelp: $showGestureHelp,
                            showShortcutEditor: $showShortcutEditor, onClose: close,
                            area: dockArea)
            }
            .overlay(alignment: .top) {
                if let notice = controller.notice {
                    Text(notice)
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .environment(\.colorScheme, .dark)
                        .padding(.top, screen.minY + 12)
                        .padding(.horizontal, 20)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: controller.notice)
            .overlay(alignment: .bottom) {
                // Full screen has no suggestion bar, so what Dictate hears is shown here.
                // Tap it to stop.
                if controller.dictating, !laptop {
                    Button { controller.toggleDictation() } label: {
                        Label(controller.dictationText.isEmpty ? "Listening…" : controller.dictationText,
                              systemImage: "mic.fill")
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .environment(\.colorScheme, .dark)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .padding(.bottom, 84)
                    .padding(.horizontal, 20)
                    .transition(.opacity)
                    .accessibilityLabel("Stop dictating")
                }
            }
            .animation(.easeInOut(duration: 0.2), value: controller.dictating)
            .overlay {
                // A closed Duo shows the back of the lid; the session carries on underneath.
                if controller.posture == .cover {
                    LidBackView(skin: skin, computerName: controller.connection.displayName,
                                status: lidStatus, onClose: close)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: controller.posture)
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
        .sheet(isPresented: $showShortcutEditor) { ShortcutEditor() }
        .sheet(isPresented: $showPairing) {
            PairingView(connection: controller.connection) { controller.reconnect() }
                .environmentObject(store)
        }
        .sheet(isPresented: $showLog) { LogView() }
    }

    private var lidStatus: String {
        if controller.waking { return "Waking…" }
        if controller.reconnecting { return "Reconnecting…" }
        return switch controller.phase {
        case .connected: "Connected · open to use"
        case .idle, .connecting: "Connecting…"
        case .disconnected: "Disconnected"
        case .needsPairing: "Open to pair"
        case .failed: "Couldn't connect · open for details"
        }
    }

    private func close() {
        controller.disconnect()
        dismiss()
    }

}

private struct PhaseOverlay: View {
    @ObservedObject var controller: SessionController
    let onClose: () -> Void
    let onPair: () -> Void
    let onShowLog: () -> Void
    @AppStorage(StreamSession.statsOverlayKey) private var showStats = false

    var body: some View {
        Group { phaseContent }
            .onAppear { syncStats() }
            .onDisappear { controller.session.stopStats() }
            .onChange(of: controller.phase) { _, _ in syncStats() }
            .onChange(of: showStats) { _, _ in syncStats() }
    }

    /// Runs the stats timer only while connected and the overlay is switched on.
    private func syncStats() {
        if showStats, controller.phase == .connected { controller.session.startStats() }
        else { controller.session.stopStats() }
    }

    @ViewBuilder private var phaseContent: some View {
        switch controller.phase {
        case .idle, .connecting:
            connectingCard
        case .connected:
            ZStack(alignment: .top) {
                if controller.poorConnection {
                    VStack {
                        Label("Slow connection", systemImage: "wifi.exclamationmark")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .environment(\.colorScheme, .dark)
                            .padding(.top, 10)
                        Spacer()
                    }
                }
                if showStats, let stats = controller.stats {
                    VStack {
                        StreamStatsOverlay(stats: stats)
                            .padding(.top, 10).padding(.trailing, 12)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        Spacer()
                    }
                }
            }
            .allowsHitTesting(false)
        case .disconnected:
            StatusCard {
                Image(systemName: "pc").font(.system(size: 34))
                Text("Disconnected").font(.headline)
                HStack {
                    Button("Close", action: onClose).buttonStyle(.bordered)
                    Button("Reconnect") { controller.reconnect() }.buttonStyle(.borderedProminent)
                }
            }
        case let .needsPairing(message):
            StatusCard {
                Image(systemName: "link.badge.plus").font(.system(size: 32))
                Text("Pair with Sunshine").font(.headline)
                Text(message)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                HStack {
                    Button("Close", action: onClose).buttonStyle(.bordered)
                    Button("Pair now", action: onPair).buttonStyle(.borderedProminent)
                }
            }
        case let .failed(message):
            if controller.reconnecting {
                // A drop we're rejoining from, or a sleeping PC we're waking: show
                // "Reconnecting…" / "Waking…" until the tries run out.
                connectingCard
            } else {
                StatusCard {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32)).foregroundStyle(.yellow)
                    Text("Couldn't connect").font(.headline)
                    Text(message)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    if controller.wakeGaveUp {
                        Text("Foldside sent a wake signal, but \(controller.connection.displayName) didn't answer. The signal may not have arrived: it often can't reach a PC that's on another network.")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                    HStack {
                        Button("Close", action: onClose).buttonStyle(.bordered)
                        Button("Details", action: onShowLog).buttonStyle(.bordered)
                        Button("Try again") { controller.reconnect() }.buttonStyle(.borderedProminent)
                    }
                    if !controller.connection.macAddress.isEmpty {
                        Button { controller.wake() } label: {
                            Label("Wake this PC", systemImage: "power")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    /// The connecting card, reused for an automatic reconnect and for waking a sleeping PC —
    /// only the label and status line change. Cancel closes the session, which stops the retries.
    private var connectingCard: some View {
        let waking = controller.waking
        let verb = waking ? "Waking" : controller.reconnecting ? "Reconnecting to" : "Connecting to"
        let status = waking ? "Sent a wake signal. Waiting for it to start." : controller.statusText
        return StatusCard {
            ProgressView().controlSize(.large).tint(.white)
            Text("\(verb) \(controller.connection.displayName)…")
                .font(.headline)
            if !status.isEmpty {
                Text(status)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            if waking {
                // The wait can be long and the signal may never arrive, so Cancel stands out.
                Button("Cancel", role: .cancel, action: onClose)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Cancel", role: .cancel, action: onClose)
                    .buttonStyle(.bordered)
            }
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

/// A small monospaced panel of live stream numbers, like Moonlight's overlay. Non-interactive;
/// refreshed about once a second from `StreamSession.stats`.
private struct StreamStatsOverlay: View {
    let stats: StreamSession.Stats

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            row("fps", String(format: "%.0f / %.0f", stats.receivedFps, stats.decodedFps))
            row("decode", String(format: "%.1f ms", stats.decodeMs))
            row("latency", stats.rttMs > 0 ? "\(stats.rttMs) ms" : "—")
            row("bitrate", String(format: "%.1f Mbps", stats.bitrateMbps))
            row("dropped", "\(stats.framesDropped)")
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value)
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
                Section {
                    help("hand.tap", "Tap, hold, drag", "Windows gets a real touch, as on a touchscreen PC")
                    help("arrow.up.and.down", "Flick with one finger", "Scroll the page")
                    help("arrow.up.left.and.arrow.down.right", "Pinch", "Zoom inside the PC's app (photos, maps)")
                    help("arrow.down.right.and.arrow.up.left", "Fit to screen", "Foldside's own zoom is reset from the dock; pinch belongs to the PC here")
                } header: {
                    Text("Direct touch mode — the phone is the PC's touchscreen")
                } footer: {
                    Text("Offered when the PC runs a recent Sunshine on Windows. The dock's input button steps through Touch, Trackpad and Direct touch.")
                }
                Section("Touch and Trackpad modes") {
                    help("hand.tap", "Two-finger tap", "Right click")
                    help("arrow.up.and.down", "Two-finger drag", "Scroll")
                    help("arrow.up.left.and.arrow.down.right", "Pinch", "Zoom in and out")
                    help("hand.tap", "Two-finger double tap", "Zoom to 2× / back to fit")
                }
                Section("Everywhere") {
                    help("arrow.up.and.down.and.arrow.left.and.right", "Three-finger drag", "Move around when zoomed")
                    help("keyboard", "Three-finger tap", "Show or hide the keyboard")
                }
                Section("On iPhone Duo") {
                    Label("Folding or unfolding refits the PC's screen to the 5.4″ cover or the 7.6″ inner screen. Pinch to zoom in on details.", systemImage: "iphone.gen3")
                    Label("Hold it in portrait and bend it like a laptop: the PC's screen sits in the lid above the fold, the keyboard and trackpad below.", systemImage: "laptopcomputer")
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
