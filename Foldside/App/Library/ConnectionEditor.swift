import SwiftUI

struct ConnectionEditor: View {
    @EnvironmentObject private var store: ConnectionStore
    @Environment(\.dismiss) private var dismiss

    @State private var c: Connection
    @State private var password = ""
    @State private var gatewayPassword = ""
    @State private var resolutionChoice: ResolutionChoice
    @State private var customW = 1920
    @State private var customH = 1080
    @State private var showAdvanced = false
    let isNew: Bool

    init(connection: Connection, isNew: Bool) {
        _c = State(initialValue: connection)
        self.isNew = isNew
        switch connection.resolution {
        case .matchScreen:
            _resolutionChoice = State(initialValue: .matchScreen)
        case let .fixed(w, h):
            let preset = ResolutionChoice.presets.first { $0.size == CGSize(width: w, height: h) }
            _resolutionChoice = State(initialValue: preset ?? .custom)
            _customW = State(initialValue: w)
            _customH = State(initialValue: h)
        }
        _showAdvanced = State(initialValue: !connection.gatewayHost.isEmpty || connection.adminSession)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("PC name or IP address", text: $c.host)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Nickname (optional)", text: $c.name)
                } header: {
                    Text("Computer")
                } footer: {
                    Text("e.g. DESKTOP-4F2K9, 192.168.1.20 or my-pc.tailnet.ts.net. Add :port for a non-standard port.")
                }

                Section("Sign in") {
                    TextField("User name or Microsoft account email", text: $c.username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(isNew ? "Password" : "Password (leave blank to keep)", text: $password)
                        .textContentType(.password)
                    TextField("Domain (optional)", text: $c.domain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Picker("Resolution", selection: $resolutionChoice) {
                        ForEach(ResolutionChoice.allCases) { Text($0.label).tag($0) }
                    }
                    if resolutionChoice == .custom {
                        Stepper("Width  \(customW)", value: $customW, in: 640...7680, step: 16)
                        Stepper("Height  \(customH)", value: $customH, in: 480...4320, step: 16)
                    }
                    if resolutionChoice == .matchScreen {
                        Picker("Sharpness", selection: $c.sharpness) {
                            ForEach(Connection.Sharpness.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Text size")
                            Spacer()
                            Text("\(c.textSize)%").foregroundStyle(.secondary).monospacedDigit()
                        }
                        Slider(value: Binding(get: { Double(c.textSize) }, set: { c.textSize = Int($0) }),
                               in: 75...200, step: 25)
                    }
                    Picker("Quality", selection: $c.quality) {
                        ForEach(Connection.Quality.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("H.264 video", isOn: $c.useH264)
                } header: {
                    Text("Display")
                } footer: {
                    Text((resolutionChoice == .matchScreen
                         ? "Windows resizes to fit your screen, and again when you fold or unfold the phone. Sharpness trades crispness for bandwidth."
                         : "A fixed size is shown scaled to fit; pinch to zoom.")
                         + " H.264 is decoded by the phone's video hardware: smoother video and scrolling on less bandwidth. Turn it off if the screen stays black or garbled.")
                }

                Section("Touch") {
                    Picker("Start in", selection: $c.defaultInputMode) {
                        ForEach(InputMode.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                    }
                    Picker("Color", selection: $c.tint) {
                        ForEach(Connection.Tint.allCases) { t in
                            Label(t.rawValue.capitalized, systemImage: "circle.fill").tint(t.color).tag(t)
                        }
                    }
                }

                Section(isExpanded: $showAdvanced) {
                    Toggle("Connect to admin/console session", isOn: $c.adminSession)
                    TextField("Gateway (optional)", text: $c.gatewayHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    if !c.gatewayHost.isEmpty {
                        Stepper("Gateway port  \(c.gatewayPort)", value: $c.gatewayPort, in: 1...65535)
                        TextField("Gateway user (blank = same as above)", text: $c.gatewayUsername)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !c.gatewayUsername.isEmpty {
                            SecureField("Gateway password", text: $gatewayPassword)
                        }
                    }
                } header: {
                    Text("Advanced")
                }
            }
            .navigationTitle(isNew ? "Add Computer" : "Edit Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(c.host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func save() {
        var out = c
        out.host = c.host.trimmingCharacters(in: .whitespacesAndNewlines)
        switch resolutionChoice {
        case .matchScreen: out.resolution = .matchScreen
        case .custom: out.resolution = .fixed(width: customW - customW % 2, height: customH)
        default:
            let s = resolutionChoice.size
            out.resolution = .fixed(width: Int(s.width), height: Int(s.height))
        }
        // nil = leave Keychain untouched; on a new entry an empty password is fine.
        store.upsert(out,
                     password: (isNew || !password.isEmpty) ? password : nil,
                     gatewayPassword: gatewayPassword.isEmpty ? nil : gatewayPassword)
        dismiss()
    }
}

enum ResolutionChoice: String, CaseIterable, Identifiable {
    case matchScreen, hd720, hdPlus, fullHD, qhd, custom
    var id: String { rawValue }

    static var presets: [ResolutionChoice] { [.hd720, .hdPlus, .fullHD, .qhd] }

    var label: String {
        switch self {
        case .matchScreen: "Match this screen"
        case .hd720: "1280 × 720"
        case .hdPlus: "1600 × 900"
        case .fullHD: "1920 × 1080"
        case .qhd: "2560 × 1440"
        case .custom: "Custom"
        }
    }

    var size: CGSize {
        switch self {
        case .hd720: CGSize(width: 1280, height: 720)
        case .hdPlus: CGSize(width: 1600, height: 900)
        case .fullHD: CGSize(width: 1920, height: 1080)
        case .qhd: CGSize(width: 2560, height: 1440)
        default: .zero
        }
    }
}
