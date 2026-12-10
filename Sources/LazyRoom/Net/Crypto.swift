import CommonCrypto
import CryptoKit
import Foundation

// Security model
// ==============
// Every connection runs an authenticated key exchange before anything else is accepted:
//
//   client → host   ClientHello  "LZR4" | protocol u16 | client X25519 public key | client nonce
//   host → client   ServerHello  "LZR4" | protocol u16 | host X25519 public key | host nonce | salt | host proof
//   client → host   ClientFinish client proof
//
//   pw      = PBKDF2-HMAC-SHA256(house code, salt, 600 000 rounds)     (the code itself never travels)
//   T       = SHA-256(ClientHello | host public key | host nonce | salt)
//   master  = HKDF-SHA256(X25519 shared secret, salt: pw, info: "LazyRoom v4 master" | T)
//   proofs  = HMAC-SHA256 over T with keys derived from master ("host-finished" / "client-finished")
//   traffic = ChaCha20-Poly1305 with one key per direction derived from master,
//             nonce = message counter (so a replayed, dropped or reordered message fails to decrypt)
//
// Properties: a passive eavesdropper can't read or alter anything (fresh ephemeral keys every
// connection, so also forward secrecy) and can't even test password guesses, because the proofs
// also depend on the X25519 secret. Someone without the code can't join, and a fake host can't
// fool a joiner (the joiner checks the host's proof before revealing anything). The weakest
// spot is that an active attacker who connects can take one host proof away to guess codes
// offline. That's why codes are machine-generated (60 random bits) and stretched with PBKDF2:
// guessing one would take far longer than the universe has existed.

/// The household's shared secret: 12 random Crockford-base32 characters (60 bits), shown as XXXX-XXXX-XXXX.
enum HouseCode {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    static let length = 12

    static func generate() -> String {
        var rng = SystemRandomNumberGenerator()   // arc4random: a cryptographic RNG
        return format(String((0..<length).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] }))
    }

    /// Accepts any capitalization, spaces and dashes, and the usual look-alikes (O→0, I/L→1).
    /// Returns nil unless it's exactly a well-formed code.
    static func normalize(_ s: String) -> String? {
        var out = ""
        for ch in s.uppercased() {
            switch ch {
            case "-", " ", "\t": continue
            case "O": out.append("0")
            case "I", "L": out.append("1")
            default:
                guard alphabet.contains(ch) else { return nil }
                out.append(ch)
            }
        }
        return out.count == length ? out : nil
    }

    static func format(_ normalized: String) -> String {
        let c = Array(normalized)
        guard c.count == length else { return normalized }
        return String(c[0..<4]) + "-" + String(c[4..<8]) + "-" + String(c[8..<12])
    }

    static let rounds: UInt32 = 600_000   // OWASP's 2023 recommendation for PBKDF2-HMAC-SHA256

    /// Slow on purpose (~0.1–0.3 s): turns each code guess into real work.
    static func stretch(_ normalized: String, salt: Data) -> SymmetricKey? {
        let pw = Array(normalized.utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { s in
            pw.withUnsafeBufferPointer { p in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     p.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) }, pw.count,
                                     s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                                     &out, out.count)
            }
        }
        defer { for i in out.indices { out[i] = 0 } }
        return status == kCCSuccess ? SymmetricKey(data: out) : nil
    }
}

func randomBytes(_ n: Int) -> Data {
    var d = Data(count: n)
    let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) } == errSecSuccess
    precondition(ok, "system random number generator failed")
    return d
}

/// Why a host turned a connection away (sent in the clear, before or instead of a key exchange).
enum RejectReason: UInt8 {
    case version = 1, busy = 2, badCode = 3

    var message: String {
        switch self {
        case .version: return "Version mismatch: the host runs a different LazyRoom build. Everyone needs the same version."
        case .busy: return "The host turned this Mac away: it's full, or it has paused connections from here after too many wrong house codes. Try again in a few minutes."
        case .badCode: return "Wrong house code. Ask whoever is hosting for the code shown in their toolbar."
        }
    }
}

enum Handshake {
    static let magic = Data("LZR4".utf8)
    static let protocolVersion = UInt16(kProtocolVersion)
    static let clientHelloSize = 4 + 2 + 32 + 32
    static let serverHelloSize = 4 + 2 + 32 + 32 + 16 + 32
    static let finishSize = 32

    struct Keys {
        let master: SymmetricKey
        let transcript: Data

        func sub(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master, info: Data(("LazyRoom v4 " + label).utf8), outputByteCount: 32)
        }
        var hostProof: Data { Data(HMAC<SHA256>.authenticationCode(for: transcript, using: sub("host-finished"))) }
        func clientProof(after hostProof: Data) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: transcript + hostProof, using: sub("client-finished")))
        }
        func channel(isClient: Bool) -> SecureChannel {
            let c2s = sub("c2s"), s2c = sub("s2c")
            return SecureChannel(sendKey: isClient ? c2s : s2c, recvKey: isClient ? s2c : c2s)
        }
    }

    /// Mixes the X25519 secret and the stretched code into the session master key.
    static func keys(myPrivate: Curve25519.KeyAgreement.PrivateKey, peerPublic: Data,
                     clientHello: Data, hostPublic: Data, hostNonce: Data, salt: Data, pw: SymmetricKey) -> Keys? {
        guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic),
              let shared = try? myPrivate.sharedSecretFromKeyAgreement(with: peer) else { return nil }
        // A low-order public key gives an all-zero secret; refuse it outright.
        let allZero = shared.withUnsafeBytes { $0.allSatisfy { $0 == 0 } }
        guard !allZero else { return nil }
        let transcript = Data(SHA256.hash(data: clientHello + hostPublic + hostNonce + salt))
        let pwData = pw.withUnsafeBytes { Data($0) }
        let master = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: pwData,
                                                    sharedInfo: Data("LazyRoom v4 master".utf8) + transcript, outputByteCount: 32)
        return Keys(master: master, transcript: transcript)
    }

    /// Constant-time comparison (a timing difference must not reveal how much of a proof matched).
    static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

/// ChaCha20-Poly1305 with a per-direction key and a message counter as the nonce.
/// The counter is never sent: each side knows which message number comes next, so
/// replaying, dropping, reordering or editing a message makes decryption fail.
struct SecureChannel {
    let sendKey: SymmetricKey
    let recvKey: SymmetricKey
    private(set) var sendCounter: UInt64 = 0
    private(set) var recvCounter: UInt64 = 0

    init(sendKey: SymmetricKey, recvKey: SymmetricKey) {
        self.sendKey = sendKey
        self.recvKey = recvKey
    }

    private static func nonce(_ n: UInt64) -> ChaChaPoly.Nonce {
        var b = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { b[4 + i] = UInt8((n >> (56 - 8 * UInt64(i))) & 0xFF) }
        return try! ChaChaPoly.Nonce(data: b)
    }

    mutating func seal(_ plaintext: Data) -> Data? {
        guard sendCounter < UInt64.max,
              let box = try? ChaChaPoly.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter)) else { return nil }
        sendCounter += 1
        return Data(box.ciphertext) + box.tag   // rebased: CryptoKit hands back a slice
    }

    mutating func open(_ data: Data) -> Data? {
        guard data.count >= 16, recvCounter < UInt64.max,
              let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(recvCounter), ciphertext: data.dropLast(16), tag: data.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: recvKey) else { return nil }
        recvCounter += 1
        return plain
    }
}

/// Simple token bucket: `rate` events per second, bursts up to `burst`.
struct TokenBucket {
    let rate: Double
    let burst: Double
    private var tokens: Double
    private var last: Double

    init(rate: Double, burst: Double) {
        self.rate = rate
        self.burst = burst
        tokens = burst
        last = ProcessInfo.processInfo.systemUptime
    }

    mutating func take(_ n: Double = 1) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        tokens = min(burst, tokens + (now - last) * rate)
        last = now
        guard tokens >= n else { return false }
        tokens -= n
        return true
    }
}
