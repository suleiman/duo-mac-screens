import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var store: ConnectionStore
    @State private var editing: Connection?
    @State private var isNew = false
    @State private var active: Connection?
    @State private var showSetupGuide = false
    @State private var confirmDelete: Connection?
    @AppStorage("commandSendsControl") private var commandSendsControl = false
    @AppStorage("pointerSpeed") private var pointerSpeed = 1.0
    @State private var showSettings = false
    @State private var toast: String?
    @StateObject private var monitor = HostStatusMonitor()
    @Environment(\.scenePhase) private var scenePhase

    /// Hosts are only checked while the list itself is what's on screen: never during a session
    /// or behind the editor, and never in the background.
    private var probing: Bool { active == nil && editing == nil && scenePhase == .active }

    var body: some View {
        NavigationStack {
            Group {
                if store.connections.isEmpty {
                    emptyState
                } else {
                    grid
                }
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.horizontal, 20).padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: toast)
            .navigationTitle("Computers")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isNew = true
                        editing = Connection()
                    } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add computer")
                }
            }
            .sheet(item: $editing) { c in
                ConnectionEditor(connection: c, isNew: isNew)
                    .environmentObject(store)
            }
            .sheet(isPresented: $showSetupGuide) { SetupGuideView() }
            .sheet(isPresented: $showSettings) {
                SettingsView(commandSendsControl: $commandSendsControl, pointerSpeed: $pointerSpeed)
            }
            .fullScreenCover(item: $active) { c in
                SessionScreen(connection: c, store: store)
            }
            // A deep link or Shortcut set `pendingConnect`; open its session once the library
            // is on screen. `.task` catches a request that arrived during a cold launch (before
            // this view existed); `.onChange` catches one that arrives while it's already open.
            .task {
                if active == nil, let c = store.pendingConnect { active = c; store.pendingConnect = nil }
            }
            .onChange(of: store.pendingConnect) { _, new in
                if let c = new { active = c; store.pendingConnect = nil }
            }
            // Live status: check every computer when the list appears, when the app comes back to
            // the foreground or a session or the editor closes (each restarts this task), and
            // every 30 seconds while the list stays on screen.
            .task(id: probing) {
                guard probing else { return }
                while !Task.isCancelled {
                    await monitor.refresh(store.connections, store: store)
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            .onChange(of: store.connections.map(\.id)) { _, _ in
                guard probing else { return }
                Task { @MainActor in await monitor.refresh(store.connections, store: store) }
            }
            .confirmationDialog("Delete \(confirmDelete?.displayName ?? "")?", isPresented: Binding(
                get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }
            ), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let c = confirmDelete { withAnimation { store.delete(c) } }
                    confirmDelete = nil
                }
            }
        }
    }

    /// Sends a Wake-on-LAN magic packet to a saved PC so it's awake to connect to. There's no
    /// acknowledgement, so the toast only confirms it was sent. Name resolution can block, so the
    /// send runs off the main thread.
    private func wake(_ c: Connection) {
        let mac = c.macAddress, host = c.endpoint.host
        Task.detached { try? WakeOnLAN.wake(mac: mac, host: host) }
        showToast("Sent a wake signal to \(c.displayName). It may not reach a PC that's away.")
    }

    /// The card's own Wake button: send the signal, then look again once the PC has had a
    /// moment to start answering.
    private func wakeFromCard(_ c: Connection) {
        wake(c)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            guard probing else { return }
            await monitor.refresh(store.connections, store: store)
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            withAnimation { if toast == message { toast = nil } }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 480), spacing: 16)], spacing: 16) {
                ForEach(store.sorted) { c in
                    ConnectionCard(connection: c, thumbnail: store.thumbnail(for: c),
                                   status: monitor.status[c.id] ?? .unknown,
                                   onWake: { wakeFromCard(c) })
                        .onTapGesture { active = c }
                        .contextMenu {
                            Button { isNew = false; editing = c } label: { Label("Edit", systemImage: "pencil") }
                            Button { store.duplicate(c) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                            Button { UIPasteboard.general.url = c.connectURL } label: { Label("Copy connect link", systemImage: "link") }
                            if !c.macAddress.isEmpty {
                                Button { wake(c) } label: { Label("Wake this PC", systemImage: "power") }
                            }
                            Button(role: .destructive) { confirmDelete = c } label: { Label("Delete", systemImage: "trash") }
                        }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("Connects to this computer")
                }
            }
            .padding(16)

            Button { showSetupGuide = true } label: {
                Label("How to set up your Windows PC", systemImage: "questionmark.circle")
                    .font(.subheadline)
            }
            .padding(.bottom, 24)
        }
        // Its own task, so a redraw of the list mid-pull can't cancel the check.
        .refreshable {
            await Task { @MainActor in await monitor.refresh(store.connections, store: store) }.value
        }
        .background(Color(.systemGroupedBackground))
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(LinearGradient(colors: [.teal, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 110, height: 110)
                Image(systemName: "pc").font(.system(size: 48, weight: .medium)).foregroundStyle(.white)
            }
            Text("Add your Windows PC").font(.title2.weight(.bold))
            Text("Mirror your PC's screen with Sunshine and use it from your phone — folded like a phone or unfolded like a tiny laptop. The PC stays signed in and keeps working as usual.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 360)
            Button {
                isNew = true
                editing = Connection()
            } label: {
                Label("Add Computer", systemImage: "plus").frame(minWidth: 200)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button("How to set up your PC") { showSetupGuide = true }
                .font(.subheadline)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }
}

struct ConnectionCard: View {
    let connection: Connection
    let thumbnail: UIImage?
    var status: HostStatus = .unknown
    var onWake: (() -> Void)?

    /// An offline computer with a MAC address saved can be woken right from its card.
    private var canWake: Bool { status == .offline && !connection.macAddress.isEmpty && onWake != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    LinearGradient(colors: [connection.tint.color.opacity(0.9), connection.tint.color.opacity(0.45)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "display")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .frame(height: 170)
            .frame(maxWidth: .infinity)
            .clipped()

            HStack(spacing: 12) {
                // The dot is only a hint; the status is spelled out in the subtitle.
                Circle().fill(status.color).frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.displayName).font(.headline).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText)
                Spacer()
                if canWake {
                    Button("Wake") { onWake?() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Wake \(connection.displayName)")
                } else {
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(14)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var subtitle: String {
        var parts: [String] = []
        if let label = status.label { parts.append(label) }
        parts.append(connection.host)
        parts.append("\(connection.streamMode.height)p\(connection.streamMode.fps)")
        if let d = connection.lastConnected {
            parts.append(d.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }

    /// Name first, then the status in words, then the rest of the subtitle.
    private var accessibilityText: String {
        "\(connection.displayName), \(subtitle)"
    }
}

extension Connection.Tint {
    var color: Color {
        switch self {
        case .teal: .teal
        case .indigo: .indigo
        case .orange: .orange
        case .pink: .pink
        case .green: .green
        case .slate: Color(red: 0.36, green: 0.42, blue: 0.5)
        }
    }
}

struct SettingsView: View {
    @Binding var commandSendsControl: Bool
    @Binding var pointerSpeed: Double
    @AppStorage("autoReconnect") private var autoReconnect = true
    @AppStorage("autoReconnectTimeout") private var autoReconnectTimeout = 60.0
    @AppStorage("wakeBeforeConnect") private var wakeBeforeConnect = true
    @AppStorage("lowPowerStreaming") private var lowPowerStreaming = true
    @AppStorage("lowPowerStreamingThreshold") private var lowPowerStreamingThreshold = 20
    @ObservedObject private var shortcuts = KeyShortcutStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Reconnect after a drop", isOn: $autoReconnect)
                    if autoReconnect {
                        Picker("Keep trying for", selection: $autoReconnectTimeout) {
                            Text("30 seconds").tag(30.0)
                            Text("1 minute").tag(60.0)
                            Text("2 minutes").tag(120.0)
                        }
                    }
                    Toggle("Wake before connecting", isOn: $wakeBeforeConnect)
                    Toggle("Low Power streaming", isOn: $lowPowerStreaming)
                    if lowPowerStreaming {
                        Picker("Ease off below", selection: $lowPowerStreamingThreshold) {
                            Text("10%").tag(10)
                            Text("20%").tag(20)
                            Text("30%").tag(30)
                            Text("50%").tag(50)
                        }
                    }
                } header: {
                    Text("Connection")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("If the stream drops unexpectedly, Foldside rejoins the same desktop automatically — a few tries over this long — before showing the error. A pairing problem or a disconnect you ask for is never retried.")
                        Text("Wake before connecting: if a computer with a MAC address saved can't be reached, Foldside sends the wake signal itself and keeps trying for up to 90 seconds.")
                        Text("Low Power streaming eases the stream down — lower bitrate, 30 fps — when the phone enters Low Power Mode or the battery falls below this level, then restores full quality once it's charging or recovered. It keeps a long session away from home from draining the battery.")
                    }
                }
                Section {
                    Toggle("⌘ Command sends Ctrl", isOn: $commandSendsControl)
                } header: {
                    Text("Hardware keyboard")
                } footer: {
                    Text("Off: ⌘ is the Windows key. On: ⌘C / ⌘V work like Ctrl+C / Ctrl+V.")
                }
                Section {
                    NavigationLink {
                        ShortcutList()
                    } label: {
                        LabeledContent("My shortcuts", value: "\(shortcuts.shortcuts.count)")
                    }
                } header: {
                    Text("Keyboard")
                } footer: {
                    Text("Key combinations you save once, like Alt+F4 or Win+V, and send with one tap from ⋯ → Send or the key strip.")
                }
                Section("Trackpad") {
                    VStack(alignment: .leading) {
                        Text("Pointer speed")
                        Slider(value: $pointerSpeed, in: 0.5...2.5, step: 0.1) {
                            Text("Pointer speed")
                        } minimumValueLabel: { Image(systemName: "tortoise") } maximumValueLabel: { Image(systemName: "hare") }
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
                    LabeledContent("Streaming", value: "moonlight-common-c (GameStream)")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct SetupGuideView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    step(1, "Install Sunshine",
                         "Download it from github.com/LizardByte/Sunshine and install it. It runs in the background and starts with Windows.")
                    step(2, "Set a Sunshine login",
                         "Open https://localhost:47990 on the PC and create a user name and password for its web page.")
                    step(3, "Keep the “Desktop” app",
                         "Sunshine comes with an app called Desktop. Streaming it mirrors whatever is on the PC's screen; nothing on the PC is locked or signed out.")
                    step(4, "Allow it through the firewall",
                         "The installer does this. If connecting fails, allow TCP 47984, 47989, 48010 and UDP 47998–48000 and 48010.")
                } header: {
                    Text("On the PC")
                }
                Section {
                    step(1, "Add the PC", "Tap +, then enter the PC's Tailscale name or IP address.")
                    step(2, "Pair", "Tap “Pair with Sunshine…”. Type the PIN shown into the PIN tab of Sunshine's web page.")
                    step(3, "Connect", "Tap the PC in the list. You see and control the PC's live screen.")
                } header: {
                    Text("On the iPhone")
                }
                Section {
                    Text("Tailscale (or another VPN) on both the PC and the phone lets you connect from anywhere without opening ports to the internet. If iOS asks, allow Foldside to find devices on your local network.")
                        .font(.subheadline)
                } header: {
                    Text("Away from home")
                }
            }
            .navigationTitle("Set up your PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(n)")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
