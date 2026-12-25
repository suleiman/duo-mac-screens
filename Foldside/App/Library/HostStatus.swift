import Foundation
import Network
import SwiftUI

/// Whether a saved computer can be reached right now, shown on its card in the list.
enum HostStatus: Equatable {
    /// Not checked yet, or the check couldn't run. The card shows no label.
    case unknown
    case ready
    /// Sunshine reports a session already running, which connecting will rejoin.
    case inUse
    /// Sunshine answers, but this phone hasn't been paired with it.
    case notPaired
    case offline

    /// The short text on the card; nil while the status isn't known.
    var label: String? {
        switch self {
        case .unknown: nil
        case .ready: "Ready"
        case .inUse: "In use"
        case .notPaired: "Not paired"
        case .offline: "Offline"
        }
    }

    var color: Color {
        switch self {
        case .unknown: Color(.systemGray4)
        case .ready, .inUse: .green
        case .notPaired: .orange
        case .offline: Color(.systemGray)
        }
    }
}

/// How long one host may take to answer before it counts as offline.
private let probeCap: TimeInterval = 3

/// Checks every saved computer at once and publishes what it finds. Each check is a single
/// unauthenticated request (Sunshine's plain-HTTP serverinfo, or a bare TCP connect for Screen
/// Sharing) with a short cap, so a host that silently drops packets can't hold the list up.
/// The list decides when to check; nothing here runs on its own.
@MainActor
final class HostStatusMonitor: ObservableObject {
    @Published private(set) var status: [UUID: HostStatus] = [:]

    func refresh(_ connections: [Connection], store: ConnectionStore) async {
        // Forget computers that were deleted.
        let ids = Set(connections.map(\.id))
        let kept = status.filter { ids.contains($0.key) }
        if kept.count != status.count { status = kept }

        let targets = connections.map { (connection: $0, paired: store.isPaired($0.id)) }
        await withTaskGroup(of: (UUID, HostStatus).self) { group in
            for target in targets {
                group.addTask {
                    let result = await HostStatusMonitor.probe(target.connection, paired: target.paired)
                    return (target.connection.id, result)
                }
            }
            for await (id, result) in group {
                // A check cut short (a session started, the app left the foreground) says nothing.
                if Task.isCancelled { continue }
                if result != .unknown, status[id] != result { status[id] = result }
            }
        }
    }

    // MARK: Probes

    private nonisolated static func probe(_ c: Connection, paired: Bool) async -> HostStatus {
        switch RemoteCapability.resolvedBackend(for: c.backend) {
        case .moonlight:
            let ep = c.endpoint
            guard !ep.host.isEmpty else { return .unknown }
            // The client needs a certificate even for plain HTTP; this reuses the saved one.
            guard let identity = try? ClientIdentity.load(for: c.id) else { return .unknown }
            let client = GameStreamClient(host: ep.host, httpPort: ep.port, identity: identity, serverCertPEM: nil)
            return await capped {
                guard let info = try? await client.serverInfo(https: false, timeout: probeCap, quiet: true) else {
                    return .offline
                }
                if !paired { return .notPaired }
                return info.currentGame != 0 || info.state.hasSuffix("_SERVER_BUSY") ? .inUse : .ready
            }
        case .screenSharing:
            let ep = c.screenSharingEndpoint
            guard !ep.host.isEmpty else { return .unknown }
            return await capped {
                await tcpReachable(host: ep.host, port: ep.port) ? .ready : .offline
            }
        }
    }

    /// Runs a check against a hard deadline: whichever finishes first wins, and a check that
    /// outlives the deadline counts as offline.
    private nonisolated static func capped(_ check: @escaping @Sendable () async -> HostStatus) async -> HostStatus {
        await withTaskGroup(of: HostStatus?.self, returning: HostStatus.self) { group in
            group.addTask { await check() }
            group.addTask {
                try? await Task.sleep(for: .seconds(probeCap + 0.5))
                return nil
            }
            var first: HostStatus?
            if let finished = await group.next() { first = finished }
            group.cancelAll()
            return first ?? .offline
        }
    }

    /// A plain TCP connect, closed as soon as it succeeds. No login is attempted.
    private nonisolated static func tcpReachable(host: String, port: Int) async -> Bool {
        guard let raw = UInt16(exactly: port), let nwPort = NWEndpoint.Port(rawValue: raw) else { return false }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let gate = ProbeGate()
        let reachable = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        gate.finish(true)
                    case .waiting, .failed, .cancelled:
                        // `.waiting` means refused or no route; don't sit through the retry.
                        gate.finish(false)
                    default:
                        break
                    }
                }
                gate.wait(continuation)
                conn.start(queue: .global(qos: .utility))
            }
        } onCancel: {
            gate.finish(false)
        }
        conn.stateUpdateHandler = nil
        conn.cancel()
        return reachable
    }
}

/// Resumes a probe's continuation exactly once, whichever of the connection's state handler
/// or the task's cancellation gets there first.
private final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func wait(_ c: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if let done = result {
            lock.unlock()
            c.resume(returning: done)
            return
        }
        continuation = c
        lock.unlock()
    }

    func finish(_ value: Bool) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = value
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}
