import AppIntents

/// A saved PC, exposed to Shortcuts and Spotlight so each one shows up as its own
/// "Connect to <name>" action. Backed by `ConnectionStore.shared`.
struct ComputerEntity: AppEntity {
    let id: UUID
    let name: String
    let host: String

    init(id: UUID, name: String, host: String) {
        self.id = id
        self.name = name
        self.host = host
    }

    init(_ connection: Connection) {
        self.init(id: connection.id, name: connection.displayName, host: connection.host)
    }

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Computer"
    static var defaultQuery = ComputerQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(host)")
    }
}

/// Lists the saved PCs so they can be picked in Shortcuts and suggested in Spotlight.
struct ComputerQuery: EnumerableEntityQuery {
    @MainActor
    func allEntities() async throws -> [ComputerEntity] {
        ConnectionStore.shared.connections.map(ComputerEntity.init)
    }

    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [ComputerEntity] {
        ConnectionStore.shared.connections
            .filter { identifiers.contains($0.id) }
            .map(ComputerEntity.init)
    }
}

/// Opens Foldside and starts a session with the chosen PC. Keeping it in-process (no extension)
/// lets it reach the connection library and the Keychain pairing, same as the UI.
struct ConnectComputerIntent: AppIntent {
    static var title: LocalizedStringResource = "Connect to Computer"
    static var description = IntentDescription("Opens Foldside and connects to one of your saved PCs.")
    static var openAppWhenRun = true

    @Parameter(title: "Computer")
    var computer: ComputerEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Connect to \(\.$computer)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let match = ConnectionStore.shared.connection(id: computer.id) else {
            throw FoldsideIntentError.computerNotFound
        }
        // LibraryView watches this and opens the session once it's on screen.
        ConnectionStore.shared.pendingConnect = match
        return .result()
    }
}

enum FoldsideIntentError: Swift.Error, CustomLocalizedStringResourceConvertible {
    case computerNotFound

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .computerNotFound: "That computer is no longer in Foldside."
        }
    }
}

/// Surfaces "Connect to <name>" in Shortcuts and Spotlight for every saved PC.
struct FoldsideShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ConnectComputerIntent(),
            phrases: [
                "Connect to \(\.$computer) in \(.applicationName)",
                "Connect \(.applicationName) to \(\.$computer)",
            ],
            shortTitle: "Connect to Computer",
            systemImageName: "display"
        )
    }
}
