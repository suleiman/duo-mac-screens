import SwiftUI

struct ConnectionEditor: View {
    @EnvironmentObject private var store: ConnectionStore
    @Environment(\.dismiss) private var dismiss

    @State private var c: Connection
    @State private var resolutionChoice: ResolutionChoice
    @State private var autoBitrate: Bool
    @State private var showAdvanced = false
    @State private var showPairing = false
    @State private var confirmUnpair = false
    // Screen Sharing credentials live only in the Keychain, never in `Connection`.
    @State private var ssUsername: String
    @State private var ssPassword: String
    let isNew: Bool

    init(connection: Connection, isNew: Bool) {
        _c = State(initialValue: connection)
        self.isNew = isNew
        let preset = ResolutionChoice.presets.first {
            $0.size == CGSize(width: connection.width, height: connection.height)
        }
        _resolutionChoice = State(initialValue: preset ?? .custom)
        _autoBitrate = State(initialValue: connection.bitrateKbps == 0)
        _showAdvanced = State(initialValue: connection.appName != "Desktop" || connection.port != 47989
                                            || !connection.macAddress.isEmpty)
        _ssUsername = State(initialValue: ScreenSharingCredentials.username(for: connection.id))
        _ssPassword = State(initialValue: ScreenSharingCredentials.password(for: connection.id))
    }

    private var hostIsEmpty: Bool { c.host.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The starting modes to offer: Direct touch only for a Moonlight host that hasn't said it
    /// doesn't take touch input.
    private var startModes: [InputMode] {
        InputMode.available(directTouch: c.mayOfferDirectTouch || c.defaultInputMode == .direct)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Tailscale name or IP address", text: $c.host)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Nickname (optional)", text: $c.name)
                } header: {
                    Text("Computer")
                } footer: {
                    Text("The computer to connect to, e.g. my-pc.tailnet.ts.net, 100.101.102.103 or 192.168.1.20.")
                }

                if RemoteCapability.canChooseBackend {
                    Section {
                        Picker("Protocol", selection: $c.backend) {
                            ForEach(RemoteBackend.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                    } header: {
                        Text("Protocol")
                    } footer: {
                        Text(c.backend == .moonlight
                             ? "Moonlight streams the computer's live console from Sunshine, with hardware video."
                             : "Apple Screen Sharing (VNC) reaches a Mac's login window and any user on the console, where Moonlight's input can't. No audio over Screen Sharing.")
                    }
                }

                if c.backend == .moonlight {
                    Section {
                        if store.isPaired(c.id) {
                            Label("Paired with Sunshine", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            Button("Pair again") { showPairing = true }
                                .disabled(hostIsEmpty)
                            Button("Forget pairing", role: .destructive) { confirmUnpair = true }
                        } else {
                            Button {
                                showPairing = true
                            } label: {
                                Label("Pair with Sunshine…", systemImage: "link.badge.plus")
                            }
                            .disabled(hostIsEmpty)
                        }
                    } header: {
                        Text("Pairing")
                    } footer: {
                        Text("Foldside shows a 4-digit PIN; type it into Sunshine's web page on the PC (PIN tab). You only do this once per PC.")
                    }
                } else {
                    Section {
                        TextField("Account name", text: $ssUsername)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $ssPassword)
                            .textContentType(.password)
                    } header: {
                        Text("Screen Sharing")
                    } footer: {
                        Text("A macOS account name and password. Turn on Screen Sharing on the Mac: System Settings ▸ General ▸ Sharing ▸ Screen Sharing. Stored only in this iPhone's Keychain.")
                    }
                }

                if c.backend == .moonlight {
                Section {
                    Picker("Resolution", selection: $resolutionChoice) {
                        ForEach(ResolutionChoice.allCases) { Text($0.label).tag($0) }
                    }
                    if resolutionChoice == .custom {
                        Stepper("Width  \(c.width)", value: $c.width, in: 640...7680, step: 16)
                        Stepper("Height  \(c.height)", value: $c.height, in: 360...4320, step: 16)
                    }
                    Picker("Frame rate", selection: $c.fps) {
                        Text("30").tag(30)
                        Text("60").tag(60)
                        Text("120").tag(120)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Automatic bitrate", isOn: $autoBitrate)
                    if !autoBitrate {
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Bitrate")
                                Spacer()
                                Text("\(c.bitrateKbps / 1000) Mbps").foregroundStyle(.secondary).monospacedDigit()
                            }
                            Slider(value: Binding(get: { Double(max(c.bitrateKbps, 2000)) },
                                                  set: { c.bitrateKbps = Int($0) }),
                                   in: 2000...150_000, step: 1000)
                        }
                    }
                    Toggle("Prefer HEVC (H.265)", isOn: $c.preferHEVC)
                } header: {
                    Text("Stream")
                } footer: {
                    Text("The PC's own screen is mirrored and keeps its resolution; Sunshine scales it to this size. Pick the PC's aspect ratio to avoid black bars. Automatic bitrate is \(autoBitrateLabel).")
                }

                Section {
                    Picker("Play sound on", selection: $c.sound) {
                        ForEach(SoundOutput.allCases) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Sound")
                } footer: {
                    Text("“This phone” mutes the PC's speakers while you're connected. Changes apply the next time you connect.")
                }
                }

                Section {
                    Picker("Start in", selection: $c.defaultInputMode) {
                        ForEach(startModes) { Label($0.label, systemImage: $0.symbol).tag($0) }
                    }
                    // Direct touch is Moonlight only: a host switched to Screen Sharing starts in Touch.
                    .onChange(of: c.backend) { _, _ in
                        c.defaultInputMode = c.defaultInputMode.resolved(directTouch: c.mayOfferDirectTouch)
                    }
                    Picker("Color", selection: $c.tint) {
                        ForEach(Connection.Tint.allCases) { t in
                            Label(t.rawValue.capitalized, systemImage: "circle.fill").tint(t.color).tag(t)
                        }
                    }
                } header: {
                    Text("Touch")
                } footer: {
                    if startModes.contains(.direct) {
                        Text("Direct touch sends your fingers to the PC as real touches, as if the phone were its touchscreen. It needs a recent Sunshine on Windows; elsewhere the session starts in Touch.")
                    }
                }

                Section(isExpanded: $showAdvanced) {
                    if c.backend == .moonlight {
                        TextField("Sunshine app", text: $c.appName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Stepper("HTTP port  \(c.port)", value: $c.port, in: 1...65535)
                        Text("“Desktop” mirrors the PC's screen as it is. Sunshine's default port is 47989 (its web UI is on the next port up).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Stepper("Screen Sharing port  \(c.screenSharingPort)", value: $c.screenSharingPort, in: 1...65535)
                        Text("Apple Screen Sharing (VNC) listens on 5900 by default.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    TextField("MAC address (optional)", text: $c.macAddress)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Text("Lets “Wake this PC” power it on with a Wake-on-LAN packet when it's asleep. Find it on the PC by running getmac. Reliable on the same network; may not reach a PC that's away.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Advanced")
                }
            }
            .navigationTitle(isNew ? "Add Computer" : "Edit Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(hostIsEmpty)
                }
            }
            .sheet(isPresented: $showPairing) {
                PairingView(connection: normalized)
                    .environmentObject(store)
            }
            .confirmationDialog("Forget the pairing with \(c.displayName)?", isPresented: $confirmUnpair,
                                titleVisibility: .visible) {
                Button("Forget pairing", role: .destructive) { store.clearServerCertificate(for: c.id) }
            } message: {
                Text("You'll need to pair again before connecting. To revoke this phone on the PC too, remove it in Sunshine's web UI.")
            }
        }
    }

    private var autoBitrateLabel: String {
        let m = normalized.streamMode
        return "\(Connection.autoBitrate(width: m.width, height: m.height, fps: m.fps) / 1000) Mbps"
    }

    /// The draft as it would be saved.
    private var normalized: Connection {
        var out = c
        out.host = c.host.trimmingCharacters(in: .whitespacesAndNewlines)
        out.macAddress = c.macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        out.appName = c.appName.trimmingCharacters(in: .whitespaces).isEmpty ? "Desktop" : c.appName
        if resolutionChoice != .custom {
            out.width = Int(resolutionChoice.size.width)
            out.height = Int(resolutionChoice.size.height)
        }
        out.width -= out.width % 2
        out.height -= out.height % 2
        out.bitrateKbps = autoBitrate ? 0 : max(2000, c.bitrateKbps)
        return out
    }

    private func save() {
        let saved = normalized
        // A new quality setting starts fresh instead of from a rate a slow network forced earlier.
        AdaptiveBitrate.remember(saved.effectiveBitrateKbps, for: saved)
        store.upsert(saved)
        // Screen Sharing credentials are kept only in the Keychain, never in the saved library.
        if saved.backend == .screenSharing {
            ScreenSharingCredentials.save(username: ssUsername.trimmingCharacters(in: .whitespaces),
                                          password: ssPassword, for: saved.id)
        }
        dismiss()
    }
}

enum ResolutionChoice: String, CaseIterable, Identifiable {
    case hd720, hdPlus, fullHD, wuxga, qhd, uhd, custom
    var id: String { rawValue }

    static var presets: [ResolutionChoice] { [.hd720, .hdPlus, .fullHD, .wuxga, .qhd, .uhd] }

    var label: String {
        switch self {
        case .hd720: "1280 × 720"
        case .hdPlus: "1600 × 900"
        case .fullHD: "1920 × 1080"
        case .wuxga: "1920 × 1200"
        case .qhd: "2560 × 1440"
        case .uhd: "3840 × 2160"
        case .custom: "Custom"
        }
    }

    var size: CGSize {
        switch self {
        case .hd720: CGSize(width: 1280, height: 720)
        case .hdPlus: CGSize(width: 1600, height: 900)
        case .fullHD: CGSize(width: 1920, height: 1080)
        case .wuxga: CGSize(width: 1920, height: 1200)
        case .qhd: CGSize(width: 2560, height: 1440)
        case .uhd: CGSize(width: 3840, height: 2160)
        case .custom: .zero
        }
    }
}
