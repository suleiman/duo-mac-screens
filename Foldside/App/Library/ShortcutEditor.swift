import SwiftUI

/// My shortcuts as a sheet of its own, for ⋯ → Send ▸ Edit shortcuts… during a session.
struct ShortcutEditor: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ShortcutList()
                .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } } }
        }
    }
}

/// The list of saved key combinations: add, rename, reorder and delete. Pushed from Settings,
/// and wrapped by `ShortcutEditor` mid-session.
struct ShortcutList: View {
    @ObservedObject private var store = KeyShortcutStore.shared
    @State private var editing: KeyShortcut?

    /// The built-in suggestions that aren't in the list yet.
    private var suggestions: [KeyShortcut] {
        KeyShortcut.suggestions.filter { s in !store.shortcuts.contains { $0.sendsSameKeys(as: s) } }
    }

    var body: some View {
        List {
            Section {
                ForEach(store.shortcuts) { s in
                    Button {
                        editing = s
                    } label: {
                        row(s.displayName, s.label)
                    }
                    .accessibilityHint("Edits this shortcut")
                }
                .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { store.remove(atOffsets: $0) }

                Button {
                    editing = KeyShortcut(name: "", modifiers: [Scancode.lctrl], key: 0x14) // Ctrl+T
                } label: {
                    Label("Add shortcut", systemImage: "plus")
                }
            } footer: {
                Text("Send them with one tap from ⋯ → Send during a session. The first \(KeyStripView.maxShortcuts) also sit at the start of the key strip above the keyboard.")
            }

            if !suggestions.isEmpty {
                Section("Suggestions") {
                    ForEach(suggestions) { s in
                        Button {
                            var copy = s
                            copy.id = UUID()
                            withAnimation { store.save(copy) }
                        } label: {
                            HStack {
                                row(s.name, s.label)
                                Image(systemName: "plus.circle.fill").foregroundStyle(.tint)
                            }
                        }
                        .accessibilityHint("Adds this shortcut")
                    }
                }
            }
        }
        .navigationTitle("My shortcuts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        .sheet(item: $editing) { s in
            // One that isn't in the list yet is being added, not edited.
            ShortcutForm(shortcut: s, isNew: !store.shortcuts.contains { $0.id == s.id }) { store.save($0) }
        }
    }

    private func row(_ name: String, _ combo: String) -> some View {
        HStack {
            Text(name).foregroundStyle(Color.primary)
            Spacer()
            if combo != name {
                Text(combo).foregroundStyle(Color.secondary)
            }
        }
    }
}

/// Add or edit one shortcut: a name, the four modifiers and one key.
struct ShortcutForm: View {
    @State private var draft: KeyShortcut
    private let isNew: Bool
    private let onSave: (KeyShortcut) -> Void
    @Environment(\.dismiss) private var dismiss

    init(shortcut: KeyShortcut, isNew: Bool, onSave: @escaping (KeyShortcut) -> Void) {
        _draft = State(initialValue: shortcut)
        self.isNew = isNew
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $draft.name, prompt: Text(draft.label))
                } header: {
                    Text("Name")
                } footer: {
                    Text("Leave it empty to show the keys themselves.")
                }
                Section("Modifiers") {
                    ForEach(KeyShortcut.modifierOptions) { m in
                        Toggle(m.name, isOn: modifierBinding(m.code))
                    }
                }
                Section {
                    Picker("Key", selection: $draft.key) {
                        ForEach(KeyShortcut.keyGroups) { group in
                            Section(group.title) {
                                ForEach(group.keys) { option in
                                    Text(option.name).tag(option.code)
                                }
                            }
                        }
                    }
                    .pickerStyle(.navigationLink)
                } footer: {
                    Text("Sends \(draft.label). On a Mac over Screen Sharing, Win is Command and Alt is Option.")
                }
            }
            .navigationTitle(isNew ? "New shortcut" : "Edit shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(draft)
                        dismiss()
                    }
                }
            }
        }
    }

    private func modifierBinding(_ code: UInt32) -> Binding<Bool> {
        Binding(
            get: { draft.modifiers.contains(code) },
            set: { on in
                var mods = draft.modifiers.filter { $0 != code }
                if on { mods.append(code) }
                draft.modifiers = KeyShortcut.ordered(mods)
            }
        )
    }
}
