import Foundation
import Security

/// What Sunshine reports about itself (`/serverinfo`).
struct ServerInfo {
    var hostname = ""
    var appVersion = ""
    var gfeVersion = ""
    var state = ""
    var currentGame = 0
    var httpsPort = 47984
    var paired = false
    var codecModeSupport = 0

    var majorVersion: Int { Int(appVersion.split(separator: ".").first ?? "") ?? 7 }
}

struct HostApp: Identifiable, Hashable {
    let id: Int
    let title: String
}

enum GameStreamError: LocalizedError {
    case unreachable(String)
    case notPaired
    case server(Int, String)
    case badResponse(String)
    case pairing(String)

    var errorDescription: String? {
        switch self {
        case let .unreachable(m): m
        case .notPaired: "This phone isn't paired with Sunshine on that PC."
        case let .server(code, m): m.isEmpty ? "The PC answered with error \(code)." : "\(m) (\(code))"
        case let .badResponse(m): "Unexpected answer from the PC: \(m)"
        case let .pairing(m): m
        }
    }
}

/// Talks to Sunshine's GameStream HTTP(S) API: serverinfo, applist, launch/resume,
/// cancel and PIN pairing. HTTPS uses our client certificate and trusts only the
/// server certificate we pinned while pairing.
final class GameStreamClient: @unchecked Sendable {
    /// Moonlight uses one fixed id for every client; Sunshine tells clients apart by certificate.
    static let uniqueID = "0123456789ABCDEF"
    static let deviceName = "Foldside"

    let host: String
    let httpPort: Int
    private(set) var httpsPort: Int
    private let identity: ClientIdentity
    private let tls: TLSHandler
    private let session: URLSession

    init(host: String, httpPort: Int = 47989, httpsPort: Int = 47984, identity: ClientIdentity, serverCertPEM: Data?) {
        self.host = host
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.identity = identity
        let handler = TLSHandler(identity: identity)
        if let pem = serverCertPEM { handler.pinnedDER = Crypto.pemToDER(pem) }
        tls = handler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpShouldUsePipelining = false
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.timeoutIntervalForResource = 600
        session = URLSession(configuration: cfg, delegate: handler, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: API

    /// `timeout` shortens the wait for a quick reachability check (the computer list); `quiet`
    /// keeps such a check's failures out of the connection log.
    func serverInfo(https: Bool, timeout: TimeInterval? = nil, quiet: Bool = false) async throws -> ServerInfo {
        let root = try await request(https: https, "serverinfo", [], timeout: timeout ?? (https ? 8 : 6), quiet: quiet)
        var info = ServerInfo()
        info.hostname = root.string("hostname") ?? ""
        info.appVersion = root.string("appversion") ?? ""
        info.gfeVersion = root.string("GfeVersion") ?? ""
        info.state = root.string("state") ?? ""
        info.currentGame = Int(root.string("currentgame") ?? "") ?? 0
        info.httpsPort = Int(root.string("HttpsPort") ?? "") ?? 47984
        info.paired = root.string("PairStatus") == "1"
        info.codecModeSupport = Int(root.string("ServerCodecModeSupport") ?? "") ?? 0
        if info.httpsPort > 0 { httpsPort = info.httpsPort }
        return info
    }

    func appList() async throws -> [HostApp] {
        let root = try await request(https: true, "applist", [], timeout: 10)
        return root.children.filter { $0.name == "App" }.compactMap { app in
            guard let id = Int(app.string("ID") ?? "") else { return nil }
            return HostApp(id: id, title: app.string("AppTitle") ?? "App \(id)")
        }
    }

    struct LaunchRequest {
        var appID: Int
        var width: Int
        var height: Int
        var fps: Int
        var remoteInputKey: Data
        var remoteInputKeyID: Int32
        var playAudioOnPC: Bool
    }

    /// Launches (or rejoins) the app. Returns the RTSP session URL, if the host sent one.
    func launch(_ r: LaunchRequest, resume: Bool) async throws -> String? {
        var q: [(String, String)] = [
            ("appid", String(r.appID)),
            ("mode", "\(r.width)x\(r.height)x\(r.fps)"),
            ("additionalStates", "1"),
            ("sops", "0"), // never let the host change its own display settings
            ("rikey", r.remoteInputKey.hexString),
            ("rikeyid", String(r.remoteInputKeyID)),
            ("localAudioPlayMode", r.playAudioOnPC ? "1" : "0"),
            ("surroundAudioInfo", String(0x3 << 16 | 2)), // stereo
            ("remoteControllersBitmap", "0"),
            ("gcmap", "0"),
            ("gcpersist", "0"),
        ]
        // moonlight-common-c's protocol extensions, e.g. "&corever=1".
        for pair in String(cString: LiGetLaunchUrlQueryParameters()).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { q.append((kv[0], kv[1])) }
        }
        let verb = resume ? "resume" : "launch"
        let root = try await request(https: true, verb, q, timeout: 60)
        let flag = root.string(resume ? "resume" : "gamesession")
        guard let flag, flag != "0" else {
            throw GameStreamError.badResponse(resume ? "the PC refused to resume the session"
                                                     : "the PC refused to start the app")
        }
        let url = root.string("sessionUrl0")
        return (url?.isEmpty ?? true) ? nil : url
    }

    func cancel() async throws {
        _ = try await request(https: true, "cancel", [], timeout: 20)
    }

    // MARK: Pairing

    /// GameStream PIN pairing (same exchange as Moonlight). The first request blocks until
    /// the PIN is typed into Sunshine's web UI. Returns the PC's certificate (PEM) to pin.
    func pair(pin: String) async throws -> Data {
        let info = try await serverInfo(https: false)
        let modern = info.majorVersion >= 7
        func hash(_ d: Data) -> Data { modern ? Crypto.sha256(d) : Crypto.sha1(d) }
        let hashLength = modern ? 32 : 20

        let salt = Crypto.random(16)
        let aesKey = hash(salt + Data(pin.utf8)).prefix(16)

        ml_log_line("Pairing: waiting for the PIN to be entered on the PC")
        let r1: XMLNode
        do {
            // Sunshine drops an unanswered request after 5 minutes; wait a little longer
            // so its own answer arrives instead of a local timeout.
            r1 = try await request(https: false, "pair", [
                ("devicename", Self.deviceName), ("updateState", "1"), ("phrase", "getservercert"),
                ("salt", salt.hexString), ("clientcert", identity.certPEM.hexString),
            ], timeout: 330)
        } catch GameStreamError.server(408, _) {
            throw GameStreamError.pairing("The PIN wasn't entered on the PC within 5 minutes.")
        }
        guard r1.string("paired") == "1" else {
            throw GameStreamError.pairing(info.state.hasSuffix("_SERVER_BUSY")
                ? "The PC is busy with another session. End it and try again."
                : "The PC declined pairing.")
        }
        guard let certHex = r1.string("plaincert"), !certHex.isEmpty, let serverCert = Data(hex: certHex) else {
            throw GameStreamError.pairing("Another pairing attempt is already in progress on the PC.")
        }
        tls.pinnedDER = Crypto.pemToDER(serverCert)

        do {
            let clientChallenge = Crypto.random(16)
            let encChallenge = try Crypto.aes(encrypt: true, key: Data(aesKey), clientChallenge)
            let r2 = try await pairStep([("clientchallenge", encChallenge.hexString)])
            guard let respHex = r2.string("challengeresponse"), let enc = Data(hex: respHex), enc.count >= hashLength + 16 else {
                throw GameStreamError.pairing("Pairing failed at step 2.")
            }
            let dec = try Crypto.aes(encrypt: false, key: Data(aesKey), enc)
            let serverResponse = dec.subdata(in: 0..<hashLength)
            let serverChallenge = dec.subdata(in: hashLength..<hashLength + 16)

            let clientSecret = Crypto.random(16)
            let clientSignature = try Crypto.certSignature(identity.certPEM)
            var respHash = hash(serverChallenge + clientSignature + clientSecret)
            if respHash.count < 32 { respHash.append(Data(count: 32 - respHash.count)) }
            let encResp = try Crypto.aes(encrypt: true, key: Data(aesKey), respHash)
            let r3 = try await pairStep([("serverchallengeresp", encResp.hexString)])
            guard let secretHex = r3.string("pairingsecret"), let secret = Data(hex: secretHex), secret.count > 16 else {
                throw GameStreamError.pairing("Pairing failed at step 3.")
            }
            let serverSecret = secret.subdata(in: 0..<16)
            let serverSignature = secret.subdata(in: 16..<secret.count)
            guard Crypto.verify(serverSecret, signature: serverSignature, certPEM: serverCert) else {
                throw GameStreamError.pairing("The PC's certificate didn't check out. Try again.")
            }
            let serverSignatureOfCert = try Crypto.certSignature(serverCert)
            let expected = hash(clientChallenge + serverSignatureOfCert + serverSecret)
            guard expected == serverResponse else {
                throw GameStreamError.pairing("Wrong PIN. Try again and type the PIN exactly as shown.")
            }

            let clientSecretSignature = try Crypto.sign(clientSecret, keyPEM: identity.keyPEM)
            let pairingSecret = clientSecret + clientSecretSignature
            _ = try await pairStep([("clientpairingsecret", pairingSecret.hexString)])
            do {
                _ = try await pairStep([("phrase", "pairchallenge")], https: true)
            } catch GameStreamError.notPaired {
                throw GameStreamError.pairing("Sunshine took the PIN but then refused this phone's certificate. "
                    + "Remove the old entries for this phone in Sunshine's Clients list, then try again.")
            }
        } catch {
            _ = try? await request(https: false, "unpair", [], timeout: 5)
            throw error
        }
        ml_log_line("Pairing: done")
        return serverCert
    }

    private func pairStep(_ q: [(String, String)], https: Bool = false) async throws -> XMLNode {
        let root = try await request(https: https, "pair",
                                     [("devicename", Self.deviceName), ("updateState", "1")] + q, timeout: 15)
        guard root.string("paired") == "1" else { throw GameStreamError.pairing("The PC stopped the pairing.") }
        return root
    }

    // MARK: Transport

    private func request(https: Bool, _ path: String, _ query: [(String, String)], timeout: TimeInterval,
                         quiet: Bool = false) async throws -> XMLNode {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        let params = [("uniqueid", Self.uniqueID), ("uuid", UUID().uuidString)] + query
        let queryString = params.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v)"
        }.joined(separator: "&")
        let urlString = "\(https ? "https" : "http")://\(hostPart):\(https ? httpsPort : httpPort)/\(path)?\(queryString)"
        guard let url = URL(string: urlString) else { throw GameStreamError.unreachable("“\(host)” isn't a valid host name.") }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("close", forHTTPHeaderField: "Connection")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let e as URLError {
            if !quiet {
                ml_log_line("HTTP \(path) (\(https ? "https" : "http")): \(e.code.rawValue) \(e.localizedDescription)")
            }
            switch e.code {
            case .cancelled, .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
                 .clientCertificateRequired:
                throw https ? GameStreamError.notPaired : GameStreamError.unreachable(e.localizedDescription)
            case .timedOut:
                throw GameStreamError.unreachable("The PC didn't answer in time. Is Sunshine running, and is \(host) reachable (Tailscale on)?")
            default:
                throw GameStreamError.unreachable("Can't reach Sunshine at \(host): \(e.localizedDescription)")
            }
        }
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let root = XMLNode.parse(data) else {
            if httpStatus == 401 || httpStatus == 403 { throw GameStreamError.notPaired }
            throw GameStreamError.badResponse("\(path) returned HTTP \(httpStatus)")
        }
        let code = Int(root.attributes["status_code"] ?? "") ?? httpStatus
        if code == 401 { throw GameStreamError.notPaired }
        guard code == 200 else {
            throw GameStreamError.server(code, root.attributes["status_message"] ?? "")
        }
        return root
    }
}

/// URLSession delegate: presents our client certificate, and trusts the PC's
/// self-signed certificate only if it is the one we pinned while pairing.
private final class TLSHandler: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let identity: ClientIdentity
    private let lock = NSLock()
    private var _pinned: Data?

    var pinnedDER: Data? {
        get { lock.lock(); defer { lock.unlock() }; return _pinned }
        set { lock.lock(); _pinned = newValue; lock.unlock() }
    }

    init(identity: ClientIdentity) { self.identity = identity }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler)
    }

    private func handle(_ challenge: URLAuthenticationChallenge,
                        _ done: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust, let pinned = pinnedDER,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
                  SecCertificateCopyData(leaf) as Data == pinned else {
                ml_log_line("TLS: the PC's certificate doesn't match the one saved when pairing")
                done(.cancelAuthenticationChallenge, nil)
                return
            }
            done(.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            done(.useCredential, URLCredential(identity: identity.identity, certificates: nil, persistence: .forSession))
        default:
            done(.performDefaultHandling, nil)
        }
    }
}

/// Minimal XML tree for GameStream responses.
final class XMLNode {
    let name: String
    let attributes: [String: String]
    var text = ""
    var children: [XMLNode] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func child(_ name: String) -> XMLNode? { children.first { $0.name == name } }

    func string(_ name: String) -> String? {
        child(name)?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parse(_ data: Data) -> XMLNode? {
        let builder = Builder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        guard parser.parse() else { return nil }
        return builder.root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let node = XMLNode(name: name, attributes: attributes)
            if let parent = stack.last { parent.children.append(node) } else { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }
    }
}
