import Foundation
import Security

/// Swift wrappers over MLCrypto.c (OpenSSL).
enum Crypto {
    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "Crypto failure: \(what)" }
    }

    static func random(_ count: Int) -> Data {
        var d = Data(count: count)
        let rc = d.withUnsafeMutableBytes { mlc_random($0.baseAddress!.assumingMemoryBound(to: UInt8.self), count) }
        if rc != 0 { // never expected; fall back to the system generator
            d = Data((0..<count).map { _ in UInt8.random(in: 0...255) })
        }
        return d
    }

    static func sha256(_ data: Data) -> Data {
        var out = Data(count: 32)
        data.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                mlc_sha256(src.bindMemory(to: UInt8.self).baseAddress, src.count,
                           dst.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return out
    }

    static func sha1(_ data: Data) -> Data {
        var out = Data(count: 20)
        data.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                mlc_sha1(src.bindMemory(to: UInt8.self).baseAddress, src.count,
                         dst.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return out
    }

    static func aes(encrypt: Bool, key: Data, _ data: Data) throws -> Data {
        guard key.count == 16, data.count % 16 == 0 else { throw Failure(what: "AES input size") }
        var out = Data(count: data.count)
        let rc = key.withUnsafeBytes { k in
            data.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    mlc_aes128_ecb(encrypt ? 1 : 0, k.bindMemory(to: UInt8.self).baseAddress,
                                   src.bindMemory(to: UInt8.self).baseAddress, src.count,
                                   dst.bindMemory(to: UInt8.self).baseAddress)
                }
            }
        }
        guard rc == 0 else { throw Failure(what: "AES") }
        return out
    }

    /// Takes ownership of a malloc'd buffer returned by MLCrypto.
    private static func adopt(_ p: UnsafeMutablePointer<UInt8>?, _ n: Int) -> Data? {
        guard let p else { return nil }
        defer { mlc_free(p) }
        return Data(bytes: p, count: n)
    }

    private static func adopt(_ p: UnsafeMutablePointer<CChar>?, _ n: Int) -> Data? {
        guard let p else { return nil }
        defer { mlc_free(p) }
        return Data(bytes: p, count: n)
    }

    static func generateIdentity() throws -> (certPEM: Data, keyPEM: Data, p12: Data) {
        var c: UnsafeMutablePointer<CChar>?, cl = 0
        var k: UnsafeMutablePointer<CChar>?, kl = 0
        var p: UnsafeMutablePointer<UInt8>?, pl = 0
        let rc = mlc_generate_identity(&c, &cl, &k, &kl, &p, &pl)
        let cert = adopt(c, cl), key = adopt(k, kl), p12 = adopt(p, pl)
        guard rc == 0, let cert, let key, let p12 else { throw Failure(what: "generating the client certificate") }
        return (cert, key, p12)
    }

    static func pemToDER(_ pem: Data) -> Data? {
        var out: UnsafeMutablePointer<UInt8>?, n = 0
        let rc = pem.withUnsafeBytes { mlc_pem_to_der($0.bindMemory(to: CChar.self).baseAddress, $0.count, &out, &n) }
        let d = adopt(out, n)
        return rc == 0 ? d : nil
    }

    static func certSignature(_ pem: Data) throws -> Data {
        var out: UnsafeMutablePointer<UInt8>?, n = 0
        let rc = pem.withUnsafeBytes { mlc_cert_signature($0.bindMemory(to: CChar.self).baseAddress, $0.count, &out, &n) }
        guard rc == 0, let d = adopt(out, n) else { throw Failure(what: "reading a certificate signature") }
        return d
    }

    static func sign(_ data: Data, keyPEM: Data) throws -> Data {
        var out: UnsafeMutablePointer<UInt8>?, n = 0
        let rc = keyPEM.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                mlc_sign_sha256(k.bindMemory(to: CChar.self).baseAddress, k.count,
                                d.bindMemory(to: UInt8.self).baseAddress, d.count, &out, &n)
            }
        }
        guard rc == 0, let s = adopt(out, n) else { throw Failure(what: "signing") }
        return s
    }

    static func verify(_ data: Data, signature: Data, certPEM: Data) -> Bool {
        certPEM.withUnsafeBytes { c in
            data.withUnsafeBytes { d in
                signature.withUnsafeBytes { s in
                    mlc_verify_sha256(c.bindMemory(to: CChar.self).baseAddress, c.count,
                                      d.bindMemory(to: UInt8.self).baseAddress, d.count,
                                      s.bindMemory(to: UInt8.self).baseAddress, s.count) == 1
                }
            }
        }
    }
}

extension Data {
    var hexString: String { map { String(format: "%02X", $0) }.joined() }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }
}

/// This phone's GameStream client certificate. Created once, kept in the Keychain
/// (this device only), and shared by every paired PC — that's how Sunshine knows us.
final class ClientIdentity: @unchecked Sendable {
    let certPEM: Data
    let keyPEM: Data
    let identity: SecIdentity

    private init(certPEM: Data, keyPEM: Data, identity: SecIdentity) {
        self.certPEM = certPEM
        self.keyPEM = keyPEM
        self.identity = identity
    }

    private static let lock = NSLock()
    private static var cached: ClientIdentity?

    /// Loads the identity, creating it on first use (RSA key generation takes ~1 s).
    static func load() throws -> ClientIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        if let cert = Keychain.getData(account: "client.crt"),
           let key = Keychain.getData(account: "client.key"),
           let p12 = Keychain.getData(account: "client.p12"),
           let identity = try? importP12(p12) {
            let id = ClientIdentity(certPEM: cert, keyPEM: key, identity: identity)
            cached = id
            return id
        }
        let made = try Crypto.generateIdentity()
        let identity = try importP12(made.p12)
        Keychain.setData(made.certPEM, account: "client.crt")
        Keychain.setData(made.keyPEM, account: "client.key")
        Keychain.setData(made.p12, account: "client.p12")
        ml_log_line("Created a new client certificate")
        let id = ClientIdentity(certPEM: made.certPEM, keyPEM: made.keyPEM, identity: identity)
        cached = id
        return id
    }

    private static func importP12(_ p12: Data) throws -> SecIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: MLC_P12_PASSWORD] as CFDictionary
        let status = SecPKCS12Import(p12 as CFData, options, &items)
        guard status == errSecSuccess, let list = items as? [[String: Any]],
              let first = list.first, let raw = first[kSecImportItemIdentity as String] else {
            throw Crypto.Failure(what: "importing the client certificate (\(status))")
        }
        return raw as! SecIdentity
    }
}
