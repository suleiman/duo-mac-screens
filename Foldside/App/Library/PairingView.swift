import SwiftUI

/// Pairs this phone with Sunshine: shows a PIN, which the user types into Sunshine's
/// web UI on the PC. Sunshine then trusts this phone's certificate, and we pin the PC's.
struct PairingView: View {
    let connection: Connection
    let onPaired: () -> Void

    @EnvironmentObject private var store: ConnectionStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var attempt: PairingAttempt
    @State private var showLog = false

    init(connection: Connection, onPaired: @escaping () -> Void = {}) {
        self.connection = connection
        self.onPaired = onPaired
        attempt = PairingAttempt.current(for: connection.id)
    }

    private var pin: String { attempt.pin }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    switch attempt.state {
                    case let .working(text):
                        ProgressView(text).padding(.top, 40)
                    case .waitingForPIN:
                        pinCard
                        instructions
                    case .paired:
                        VStack(spacing: 12) {
                            Image(systemName: "checkmark.seal.fill").font(.system(size: 54)).foregroundStyle(.green)
                            Text("Paired").font(.title2.weight(.bold))
                            Text("This phone can now stream \(connection.displayName)'s screen.")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button("Done") { finish() }.buttonStyle(.borderedProminent).controlSize(.large)
                        }
                        .padding(.top, 40)
                    case let .failed(message):
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.yellow)
                            Text("Pairing didn't finish").font(.title3.weight(.semibold))
                            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            HStack {
                                Button("Details") { showLog = true }.buttonStyle(.bordered)
                                Button("Try again") { attempt.start(connection: connection, store: store) }
                                    .buttonStyle(.borderedProminent)
                            }
                            .controlSize(.large)
                        }
                        .padding(.top, 40)
                    }
                }
                .padding(20)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Pair with \(connection.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Cancel only closes the sheet. The request keeps waiting on the PC, so
                    // reopening shows the same PIN instead of colliding with it.
                    Button(attempt.state == .paired ? "Done" : "Cancel") {
                        if attempt.state == .paired { finish() } else { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $showLog) { LogView() }
        }
        .onAppear { if !attempt.isRunning { attempt.start(connection: connection, store: store) } }
    }

    private var pinCard: some View {
        VStack(spacing: 8) {
            Text("PIN").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            Text(pin)
                .font(.system(size: 56, weight: .bold, design: .monospaced))
                .tracking(10)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Waiting for the PIN to be entered on the PC…").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            step(1, "On the PC, open Sunshine's web page",
                 "https://localhost:47990 on the PC itself, or \(connection.webUIURL) from another device. Accept the certificate warning and sign in.")
            step(2, "Go to the PIN tab",
                 "Type \(pin), give this phone a name (e.g. iPhone Duo), and press Send.")
            step(3, "Come back here",
                 "Pairing finishes on its own within a few seconds.")
        }
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.subheadline.weight(.bold)).foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func finish() {
        dismiss()
        onPaired()
    }
}

/// One pairing request per PC, kept outside the sheet. Sunshine holds a pending request
/// until its PIN is typed or 5 minutes pass, and refuses a second one from this phone
/// meanwhile (409). So closing the sheet, folding the phone or rotating it leaves the
/// request running, and reopening shows the same PIN.
@MainActor
final class PairingAttempt: ObservableObject {
    enum State: Equatable {
        case working(String)
        case waitingForPIN
        case paired
        case failed(String)
    }

    @Published private(set) var pin = PairingAttempt.makePIN()
    @Published private(set) var state: State = .working("Contacting Sunshine…")
    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    private static var attempts: [UUID: PairingAttempt] = [:]

    static func current(for id: UUID) -> PairingAttempt {
        if let a = attempts[id] { return a }
        let a = PairingAttempt()
        attempts[id] = a
        return a
    }

    func start(connection: Connection, store: ConnectionStore) {
        guard task == nil else { return }
        pin = Self.makePIN()
        state = .working("Contacting Sunshine…")
        let pin = pin
        task = Task { [weak self] in
            await self?.run(connection: connection, pin: pin, store: store)
            self?.task = nil
        }
    }

    private func run(connection: Connection, pin: String, store: ConnectionStore) async {
        // If an earlier request from this phone is still open on the PC, wait for Sunshine
        // to drop it rather than failing straight away.
        let deadline = Date().addingTimeInterval(330)
        do {
            // A fresh certificate per pairing: Sunshine adds an entry on every PIN and refuses
            // a certificate stored twice, so reusing one would lock this phone out.
            let identity = try await Task.detached { try ClientIdentity.generate() }.value
            let ep = connection.endpoint
            let client = GameStreamClient(host: ep.host, httpPort: ep.port, identity: identity, serverCertPEM: nil)
            _ = try await client.serverInfo(https: false) // reachable?
            while true {
                // Show the PIN once the request is actually waiting, not when it bounces off a 409.
                let reveal = Task { [weak self] in
                    try await Task.sleep(for: .seconds(1.2))
                    self?.state = .waitingForPIN
                }
                do {
                    let cert = try await client.pair(pin: pin)
                    reveal.cancel()
                    identity.save(for: connection.id)
                    store.setServerCertificate(cert, for: connection.id)
                    state = .paired
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    return
                } catch GameStreamError.server(409, _) where Date() < deadline {
                    reveal.cancel()
                    ml_log_line("Pairing: the PC still has an earlier request from this phone open; retrying")
                    state = .working("The PC is still holding an earlier pairing request from this phone. "
                        + "Cancel it on Sunshine's PIN page, or wait up to 5 minutes; Foldside keeps retrying.")
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    reveal.cancel()
                    throw error
                }
            }
        } catch {
            ml_log_line("Pairing failed: \(error.localizedDescription)")
            if case GameStreamError.server(409, _)? = error as? GameStreamError {
                state = .failed("The PC is still holding an earlier pairing request from this phone. "
                    + "Cancel it on Sunshine's PIN page, then try again.")
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private static func makePIN() -> String {
        (0..<4).map { _ in String(Int.random(in: 0...9)) }.joined()
    }
}

/// The connection log from the C layer (moonlight-common-c, VideoToolbox, HTTP steps).
struct LogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "Nothing logged yet." : text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .defaultScrollAnchor(.bottom)
            .navigationTitle("Connection log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { UIPasteboard.general.string = text } label: { Label("Copy", systemImage: "doc.on.doc") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { text = Self.read() }
    }

    static func read() -> String {
        var buf = [CChar](repeating: 0, count: 64 * 1024)
        let n = ml_log_copy(&buf, buf.count)
        return buf.withUnsafeBufferPointer { ptr in
            String(decoding: UnsafeRawBufferPointer(start: ptr.baseAddress, count: n), as: UTF8.self)
        }
    }
}
