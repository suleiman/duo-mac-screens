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

    var body: some View {
        NavigationStack {
            Group {
                if store.connections.isEmpty {
                    emptyState
                } else {
                    grid
                }
            }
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

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 480), spacing: 16)], spacing: 16) {
                ForEach(store.sorted) { c in
                    ConnectionCard(connection: c, thumbnail: store.thumbnail(for: c))
                        .onTapGesture { active = c }
                        .contextMenu {
                            Button { isNew = false; editing = c } label: { Label("Edit", systemImage: "pencil") }
                            Button { store.duplicate(c) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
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
            Text("Connect with Remote Desktop and use Windows from your phone — folded like a phone or unfolded like a tiny laptop.")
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
                Circle().fill(connection.tint.color).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.displayName).font(.headline).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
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
        if !connection.username.isEmpty { parts.append(connection.username) }
        parts.append(connection.host)
        if let d = connection.lastConnected {
            parts.append(d.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("⌘ Command sends Ctrl", isOn: $commandSendsControl)
                } header: {
                    Text("Hardware keyboard")
                } footer: {
                    Text("Off: ⌘ is the Windows key. On: ⌘C / ⌘V work like Ctrl+C / Ctrl+V.")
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
                    LabeledContent("RDP engine", value: "FreeRDP 3")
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
                    step(1, "Use Windows Pro, Enterprise or Education",
                         "Windows Home can't accept Remote Desktop connections. Check in Settings › System › About.")
                    step(2, "Turn on Remote Desktop",
                         "Settings › System › Remote Desktop › On. Keep “Require Network Level Authentication” on.")
                    step(3, "Find the PC's name or address",
                         "It's shown on the same Remote Desktop page (PC name), or run ipconfig for the IPv4 address.")
                    step(4, "Sign in with your Windows account",
                         "Use your Microsoft account email and password (not the PIN), or a local account's user name.")
                } header: {
                    Text("On the PC")
                }
                Section {
                    Text("Your phone and PC on the same Wi-Fi works out of the box. Away from home, use a VPN such as Tailscale or WireGuard, or a Remote Desktop Gateway. Don't expose port 3389 directly to the internet.")
                        .font(.subheadline)
                } header: {
                    Text("Connecting from outside your home")
                }
                Section {
                    Text("Allow Foldside to find devices on your local network when iOS asks. If you said no, enable it in Settings › Privacy & Security › Local Network.")
                        .font(.subheadline)
                } header: {
                    Text("On the iPhone")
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
