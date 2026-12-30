import SwiftUI

/// Floating session controls. Drag it to any edge (it snaps and remembers);
/// tap the grip to tuck it away into a small tab.
struct ControlDock: View {
    @ObservedObject var controller: SessionController
    @Binding var showGestureHelp: Bool
    @Binding var showShortcutEditor: Bool
    let onClose: () -> Void
    /// In laptop layout, the PC's screen inside the lid: the dock stays there, off the keyboard.
    var area: CGRect? = nil

    @AppStorage("dock.anchor") private var fullAnchorRaw = DockAnchor.bottomCenter.rawValue
    @AppStorage("dock.anchor.laptop") private var laptopAnchorRaw = DockAnchor.topTrailing.rawValue
    @AppStorage("dock.collapsed") private var collapsed = false
    @AppStorage(Skin.storageKey) private var skinRaw = Skin.charcoal.rawValue
    @AppStorage(KeySounds.enabledKey) private var keySounds = true
    @AppStorage(Haptics.enabledKey) private var haptics = true
    @AppStorage(LaptopKeyboardView.autocorrectKey) private var autocorrect = true
    @AppStorage(DesktopView.pointerSizeKey) private var pointerSize = 26.0
    @AppStorage(StreamSession.statsOverlayKey) private var streamStats = false
    @ObservedObject private var shortcuts = KeyShortcutStore.shared
    @GestureState private var drag: CGSize = .zero

    private var anchorRaw: Int {
        get { area == nil ? fullAnchorRaw : laptopAnchorRaw }
        nonmutating set { if area == nil { fullAnchorRaw = newValue } else { laptopAnchorRaw = newValue } }
    }

    private var anchor: DockAnchor { DockAnchor(rawValue: anchorRaw) ?? .bottomCenter }

    var body: some View {
        if let area {
            positioned
                .frame(width: area.width, height: area.height)
                .offset(x: area.minX, y: area.minY)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            positioned
        }
    }

    private var positioned: some View {
        GeometryReader { geo in
            let edge: CGFloat = area == nil ? 14 : 6
            let inset = EdgeInsets(top: max(geo.safeAreaInsets.top, edge), leading: max(geo.safeAreaInsets.leading, edge),
                                   bottom: max(geo.safeAreaInsets.bottom, edge), trailing: max(geo.safeAreaInsets.trailing, edge))
            dock
                .offset(drag)
                .gesture(
                    DragGesture(minimumDistance: 8, coordinateSpace: .named("dockSpace"))
                        .updating($drag) { v, s, _ in s = v.translation }
                        .onEnded { v in
                            let p = v.location
                            let col = p.x < geo.size.width / 3 ? 0 : (p.x > geo.size.width * 2 / 3 ? 2 : 1)
                            let row = p.y < geo.size.height / 2 ? 0 : 1
                            withAnimation(.snappy) { anchorRaw = DockAnchor(row: row, col: col).rawValue }
                        }
                )
                .padding(inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: anchor.alignment)
                .animation(.snappy, value: collapsed)
        }
        .coordinateSpace(name: "dockSpace")
    }

    @ViewBuilder private var dock: some View {
        if collapsed {
            Button { collapsed = false } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 44, height: 28)
            }
            .buttonStyle(DockButtonStyle(active: false))
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
            .accessibilityLabel("Show controls")
        } else {
            HStack(spacing: 2) {
                Button { collapsed = true } label: {
                    Image(systemName: "chevron.compact.down").frame(width: 22, height: 40)
                }
                .buttonStyle(DockButtonStyle(active: false))
                .accessibilityLabel("Hide controls")

                if controller.layout != .laptop {
                    dockButton(controller.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard",
                               "Keyboard", active: controller.keyboardVisible) { controller.toggleKeyboard() }
                }

                // Touch → Trackpad → Direct touch (where the computer takes touch input).
                dockButton(inputSymbol, controller.inputMode.label + " mode",
                           active: controller.inputMode != .touch) {
                    controller.cycleInputMode()
                }

                dockButton("macwindow", "Focus window", active: controller.windowFocus) {
                    controller.windowFocus.toggle()
                }

                dockButton("laptopcomputer", "Laptop layout", active: controller.layout == .laptop) {
                    controller.setLayout(controller.layout == .laptop ? .full : .laptop)
                }

                if controller.zoom > 1.01 {
                    dockButton("arrow.down.right.and.arrow.up.left", "Fit to screen", active: false) {
                        controller.resetZoom()
                    }
                }

                Menu {
                    Section("My shortcuts") {
                        ForEach(shortcuts.shortcuts) { s in
                            Button { controller.sendCombo(s.modifiers, s.key) } label: {
                                Text(s.displayName == s.label ? s.label : "\(s.displayName) (\(s.label))")
                            }
                        }
                        Button { showShortcutEditor = true } label: { Label("Edit shortcuts…", systemImage: "pencil") }
                    }
                    Section("Send") {
                        Button { controller.session.ctrlAltDel() } label: { Label("Ctrl + Alt + Del", systemImage: "lock") }
                        Button { controller.sendWindowsKey() } label: { Label("Windows key (Start)", systemImage: "square.grid.2x2") }
                        Button { controller.sendTaskManager() } label: { Label("Task Manager", systemImage: "chart.bar.doc.horizontal") }
                        Button { controller.sendCombo([Scancode.lwin], 0x20) } label: { Label("Show desktop (Win+D)", systemImage: "menubar.dock.rectangle") }
                        Button { controller.sendCombo([Scancode.lalt], Scancode.tab) } label: { Label("Switch window (Alt+Tab)", systemImage: "rectangle.on.rectangle") }
                        Button { controller.sendCombo([Scancode.lwin], Scancode.space) } label: { Label("Switch language (Win+Space)", systemImage: "globe") }
                        Button { controller.sendCombo([Scancode.lwin, Scancode.lshift], 0x1F) } label: { Label("Snip (Win+Shift+S)", systemImage: "scissors") }
                        Button { controller.paste() } label: { Label("Paste from iPhone", systemImage: "doc.on.clipboard") }
                        Button { controller.getPCClipboard() } label: { Label("Get PC clipboard", systemImage: "doc.on.clipboard.fill") }
                        Button { controller.toggleDictation() } label: {
                            Label(controller.dictating ? "Stop dictating" : "Dictate",
                                  systemImage: controller.dictating ? "mic.slash" : "mic")
                        }
                    }
                    Section("Capture") {
                        Button { controller.saveScreenshot() } label: { Label("Save screenshot", systemImage: "camera") }
                    }
                    Section("View") {
                        Picker("Layout", selection: Binding(get: { controller.layout }, set: { controller.setLayout($0) })) {
                            ForEach(SessionLayout.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                        Picker("Laptop look", selection: $skinRaw) {
                            ForEach(Skin.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                        Toggle(isOn: $keySounds) { Label("Key sounds", systemImage: "speaker.wave.2") }
                        Toggle(isOn: $haptics) { Label("Haptics", systemImage: "hand.tap") }
                        Toggle(isOn: $autocorrect) { Label("Autocorrect", systemImage: "textformat.abc.dottedunderline") }
                        Picker(selection: $pointerSize) {
                            Text("Off").tag(0.0)
                            Text("Large").tag(26.0)
                            Text("Extra large").tag(38.0)
                        } label: {
                            Label("Pointer size", systemImage: "cursorarrow")
                        }
                        .onChange(of: pointerSize) { _, _ in controller.desktopView.updateCursorLayer() }
                        Picker("Input", selection: $controller.inputMode) {
                            ForEach(controller.availableInputModes) { Label($0.label, systemImage: $0.symbol).tag($0) }
                        }
                        Toggle(isOn: $streamStats) { Label("Stream stats", systemImage: "chart.xyaxis.line") }
                        Button { controller.resetZoom() } label: { Label("Fit to screen", systemImage: "arrow.down.right.and.arrow.up.left") }
                    }
                    Section {
                        if controller.remoteResolution != .zero {
                            Text("\(Int(controller.remoteResolution.width)) × \(Int(controller.remoteResolution.height)) · \(controller.posture.label)")
                        }
                        Button { showGestureHelp = true } label: { Label("Gestures", systemImage: "hand.wave") }
                        Button(role: .destructive, action: onClose) { Label("Disconnect", systemImage: "xmark.circle") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 40)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(.white)
                .accessibilityLabel("More")

                dockButton("xmark", "Disconnect", active: false, action: onClose)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        }
    }

    private var inputSymbol: String {
        switch controller.inputMode {
        case .touch: "hand.point.up.left.fill"
        case .trackpad: "rectangle.and.hand.point.up.left.filled"
        case .direct: "hand.draw.fill"
        }
    }

    private func dockButton(_ symbol: String, _ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(DockButtonStyle(active: active))
        .accessibilityLabel(label)
    }
}

private struct DockButtonStyle: ButtonStyle {
    let active: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? Color.black : Color.white)
            .background {
                if active {
                    Capsule().fill(Color.accentColor).padding(2)
                } else if configuration.isPressed {
                    Capsule().fill(Color.white.opacity(0.18)).padding(2)
                }
            }
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
    }
}

enum DockAnchor: Int {
    case topLeading, topCenter, topTrailing, bottomLeading, bottomCenter, bottomTrailing

    init(row: Int, col: Int) { self = DockAnchor(rawValue: row * 3 + col) ?? .bottomCenter }

    var alignment: Alignment {
        switch self {
        case .topLeading: .topLeading
        case .topCenter: .top
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomCenter: .bottom
        case .bottomTrailing: .bottomTrailing
        }
    }
}
