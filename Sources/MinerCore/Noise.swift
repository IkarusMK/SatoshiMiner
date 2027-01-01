import CryptoKit
import CSecp256k1
import Foundation

enum NoiseError: LocalizedError, Equatable {
    case broken, wrongPool, certificateExpired

    var errorDescription: String? {
        switch self {
        case .broken: String(localized: "The encrypted connection was damaged.")
        case .wrongPool: String(localized: "This is not the pool the key belongs to.")
        case .certificateExpired: String(localized: "The pool's certificate is not valid right now. Check the clocks of both computers.")
        }
    }
}

/// The pool's public key. With it the miner knows it talks to the right pool.
public struct PoolKey: Equatable, Sendable {
    private static let prefix = Data([1, 0])

    let xOnly: Data

    init(xOnly: Data) { self.xOnly = xOnly }

    /// Base58check with the two version bytes 1, 0 (Stratum V2, 4.7).
    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bytes = Base58.decodeChecked(text), bytes.count == 34, bytes.prefix(2) == Self.prefix else { return nil }
        xOnly = Data(bytes.dropFirst(2))
    }
}

/// The address of a Stratum V2 pool (specification, 4.7):
/// stratum2+tcp://host:port/key
public struct PoolLink: Equatable {
    public let host: String
    public let port: UInt16?
    public let key: String?

    public init?(_ text: String) {
        guard let link = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["stratum2+tcp", "stratum+tcp"].contains(link.scheme), let host = link.host, !host.isEmpty
        else { return nil }
        let path = link.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.host = host
        port = link.port.flatMap(UInt16.init(exactly:))
        key = path.isEmpty ? nil : path
    }
}

/// One direction of the encrypted line. Every message uses up one nonce.
struct NoiseCipher {
    static let tagSize = 16
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private func nonce() throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        bytes.appendLittleEndian(counter)
        return try ChaChaPoly.Nonce(data: bytes)
    }

    mutating func seal(_ plain: Data, authenticating extra: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.seal(plain, using: key, nonce: nonce(), authenticating: extra)
        counter += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ sealed: Data, authenticating extra: Data = Data()) throws -> Data {
        guard sealed.count >= Self.tagSize else { throw NoiseError.broken }
        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce(), ciphertext: sealed.dropLast(Self.tagSize),
                                               tag: sealed.suffix(Self.tagSize))
            let plain = try ChaChaPoly.open(box, using: key, authenticating: extra)
            counter += 1
            return plain
        } catch { throw NoiseError.broken }
    }
}

/// Running state of the handshake, the same on both sides.
struct NoiseState {
    private static let name = "Noise_NX_Secp256k1+EllSwift_ChaChaPoly_SHA256"
    private var chainingKey: Data
    private var hash: Data
    private var cipher: NoiseCipher?

    init() {
        chainingKey = Data(SHA256.hash(data: Data(Self.name.utf8)))
        hash = Data(SHA256.hash(data: chainingKey))
    }

    mutating func mixHash(_ data: Data) { hash = Data(SHA256.hash(data: hash + data)) }

    mutating func mixKey(_ material: Data) {
        let (next, key) = Self.derive(chainingKey, material)
        chainingKey = next
        cipher = NoiseCipher(key: SymmetricKey(data: key))
    }

    mutating func encrypt(_ plain: Data) throws -> Data {
        let sealed = try cipher?.seal(plain, authenticating: hash) ?? plain
        mixHash(sealed)
        return sealed
    }

    mutating func decrypt(_ sealed: Data) throws -> Data {
        let plain = try cipher?.open(sealed, authenticating: hash) ?? sealed
        mixHash(sealed)
        return plain
    }

    /// Keys for both directions: from the miner, to the miner.
    func split() -> (NoiseCipher, NoiseCipher) {
        let (first, second) = Self.derive(chainingKey, Data())
        return (NoiseCipher(key: SymmetricKey(data: first)), NoiseCipher(key: SymmetricKey(data: second)))
    }

    private static func derive(_ key: Data, _ material: Data) -> (Data, Data) {
        let temporary = mac(key, material)
        let first = mac(temporary, Data([1]))
        return (first, mac(temporary, first + Data([2])))
    }

    private static func mac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }
}

/// The miner's side of the Stratum V2 handshake (specification, chapter 4).
final class NoiseHandshake {
    static let replySize = 234
    private static let keySize = 64
    /// Clocks at home are rarely exact to the second.
    private static let clockTolerance: TimeInterval = 60

    let hello: Data
    private var state = NoiseState()
    private let context: OpaquePointer
    private let secret: [UInt8]

    init() throws {
        guard let context = secp256k1_context_create(UInt32(SECP256K1_CONTEXT_NONE)) else { throw NoiseError.broken }
        self.context = context
        let blinding = SymmetricKey(size: .bits256).withUnsafeBytes(Array.init)
        secret = SymmetricKey(size: .bits256).withUnsafeBytes(Array.init)
        var encoded = [UInt8](repeating: 0, count: Self.keySize)
        let isReady = secp256k1_context_randomize(context, blinding) == 1
            && secp256k1_ellswift_create(context, &encoded, secret, blinding) == 1
        hello = Data(encoded)
        guard isReady else { throw NoiseError.broken }
        state.mixHash(hello)
        state.mixHash(Data())
    }

    deinit { secp256k1_context_destroy(context) }

    /// Checks the pool's answer and returns the ciphers for sending and receiving.
    func finish(_ reply: Data, authority: PoolKey, now: Date) throws -> (NoiseCipher, NoiseCipher) {
        guard reply.count == Self.replySize else { throw NoiseError.broken }
        let bytes = Data(reply)
        let ephemeral = bytes.prefix(Self.keySize)
        let certificateStart = 2 * Self.keySize + NoiseCipher.tagSize
        state.mixHash(ephemeral)
        state.mixKey(try sharedSecret(with: ephemeral))
        let poolKey = try state.decrypt(bytes[Self.keySize..<certificateStart])
        state.mixKey(try sharedSecret(with: poolKey))
        try check(certificate: try state.decrypt(bytes[certificateStart...]), of: poolKey, authority, now)
        return state.split()
    }

    private func sharedSecret(with other: Data) throws -> Data {
        var output = [UInt8](repeating: 0, count: 32)
        guard secp256k1_ellswift_xdh(context, &output, Array(hello), Array(other), secret, 0,
                                     secp256k1_ellswift_xdh_hash_function_bip324, nil) == 1
        else { throw NoiseError.broken }
        return Data(output)
    }

    private func check(certificate: Data, of poolKey: Data, _ authority: PoolKey, _ now: Date) throws {
        var reader = ByteReader(certificate)
        let version = try reader.integer(UInt16.self)
        let from = try reader.integer(UInt32.self)
        let until = try reader.integer(UInt32.self)
        let signature = try reader.bytes(64)
        let signed = certificate.prefix(10) + (try xOnly(poolKey))
        var key = secp256k1_xonly_pubkey()
        guard version == 0,
              secp256k1_xonly_pubkey_parse(context, &key, Array(authority.xOnly)) == 1,
              secp256k1_schnorrsig_verify(context, Array(signature), Array(SHA256.hash(data: signed)), 32, &key) == 1
        else { throw NoiseError.wrongPool }
        let time = now.timeIntervalSince1970
        guard time >= Double(from) - Self.clockTolerance, time <= Double(until) + Self.clockTolerance
        else { throw NoiseError.certificateExpired }
    }

    private func xOnly(_ encoded: Data) throws -> Data {
        var key = secp256k1_pubkey(), x = secp256k1_xonly_pubkey()
        var output = [UInt8](repeating: 0, count: 32)
        guard secp256k1_ellswift_decode(context, &key, Array(encoded)) == 1,
              secp256k1_xonly_pubkey_from_pubkey(context, &x, nil, &key) == 1,
              secp256k1_xonly_pubkey_serialize(context, &output, &x) == 1 else { throw NoiseError.broken }
        return Data(output)
    }
}
