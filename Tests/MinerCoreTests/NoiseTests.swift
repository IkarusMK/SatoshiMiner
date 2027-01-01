import CryptoKit
import CSecp256k1
import XCTest
@testable import MinerCore

/// The pool's side of the handshake, for tests only.
struct FakeResponder {
    let authority = Keys()
    var staticKeys = Keys()
    var validFrom = UInt32(Date().timeIntervalSince1970) - 60
    var validUntil = UInt32(Date().timeIntervalSince1970) + 3600
    var version: UInt16 = 0

    /// An EllSwift and an x-only key for the same secret.
    struct Keys {
        let secret: [UInt8]
        let encoded: Data
        let xOnly: Data

        init() {
            let context = secp256k1_context_create(UInt32(SECP256K1_CONTEXT_NONE))!
            defer { secp256k1_context_destroy(context) }
            secret = SymmetricKey(size: .bits256).withUnsafeBytes(Array.init)
            var encodedBytes = [UInt8](repeating: 0, count: 64)
            precondition(secp256k1_ellswift_create(context, &encodedBytes, secret, nil) == 1)
            var pair = secp256k1_keypair(), x = secp256k1_xonly_pubkey()
            var xBytes = [UInt8](repeating: 0, count: 32)
            precondition(secp256k1_keypair_create(context, &pair, secret) == 1)
            precondition(secp256k1_keypair_xonly_pub(context, &x, nil, &pair) == 1)
            precondition(secp256k1_xonly_pubkey_serialize(context, &xBytes, &x) == 1)
            encoded = Data(encodedBytes)
            xOnly = Data(xBytes)
        }

        func sign(_ digest: Data) -> Data {
            let context = secp256k1_context_create(UInt32(SECP256K1_CONTEXT_NONE))!
            defer { secp256k1_context_destroy(context) }
            var pair = secp256k1_keypair()
            precondition(secp256k1_keypair_create(context, &pair, secret) == 1)
            var signature = [UInt8](repeating: 0, count: 64)
            precondition(secp256k1_schnorrsig_sign32(context, &signature, Array(digest), &pair, nil) == 1)
            return Data(signature)
        }
    }

    private func shared(_ own: Keys, _ other: Data) -> Data {
        let context = secp256k1_context_create(UInt32(SECP256K1_CONTEXT_NONE))!
        defer { secp256k1_context_destroy(context) }
        var output = [UInt8](repeating: 0, count: 32)
        precondition(secp256k1_ellswift_xdh(context, &output, Array(other), Array(own.encoded), own.secret, 1,
                                            secp256k1_ellswift_xdh_hash_function_bip324, nil) == 1)
        return Data(output)
    }

    /// Returns the answer and the ciphers (from the miner, to the miner).
    func answer(_ hello: Data) throws -> (Data, NoiseCipher, NoiseCipher) {
        var state = NoiseState()
        state.mixHash(hello)
        state.mixHash(Data())
        let ephemeral = Keys()
        var reply = ephemeral.encoded
        state.mixHash(ephemeral.encoded)
        state.mixKey(shared(ephemeral, hello))
        reply += try state.encrypt(staticKeys.encoded)
        state.mixKey(shared(staticKeys, hello))
        var signed = Data()
        signed.appendLittleEndian(version)
        signed.appendLittleEndian(validFrom)
        signed.appendLittleEndian(validUntil)
        let signature = authority.sign(Data(SHA256.hash(data: signed + staticKeys.xOnly)))
        reply += try state.encrypt(signed + signature)
        let (first, second) = state.split()
        return (reply, first, second)
    }
}

final class NoiseTests: XCTestCase {
    private func failure(_ responder: FakeResponder, key: PoolKey? = nil,
                         change: (inout Data) -> Void = { _ in }) throws -> NoiseError? {
        let handshake = try NoiseHandshake()
        var (reply, _, _) = try responder.answer(handshake.hello)
        change(&reply)
        do {
            _ = try handshake.finish(reply, authority: key ?? PoolKey(xOnly: responder.authority.xOnly), now: Date())
            return nil
        } catch { return error as? NoiseError }
    }

    func testBothSidesCanTalk() throws {
        let responder = FakeResponder()
        let handshake = try NoiseHandshake()
        XCTAssertEqual(handshake.hello.count, 64)
        let (reply, fromMiner, toMiner) = try responder.answer(handshake.hello)
        XCTAssertEqual(reply.count, NoiseHandshake.replySize)
        var (send, receive) = try handshake.finish(reply, authority: PoolKey(xOnly: responder.authority.xOnly), now: Date())
        var poolReceive = fromMiner, poolSend = toMiner
        for text in ["first", "second", ""] {
            XCTAssertEqual(try poolReceive.open(send.seal(Data(text.utf8))), Data(text.utf8))
            XCTAssertEqual(try receive.open(poolSend.seal(Data(text.utf8))), Data(text.utf8))
        }
    }

    func testRefusesAnotherPool() throws {
        XCTAssertEqual(try failure(FakeResponder(), key: PoolKey(xOnly: FakeResponder.Keys().xOnly)), .wrongPool)
    }

    func testRefusesExpiredFutureAndUnknownCertificates() throws {
        var expired = FakeResponder()
        expired.validUntil = UInt32(Date().timeIntervalSince1970) - 600
        XCTAssertEqual(try failure(expired), .certificateExpired)
        var future = FakeResponder()
        future.validFrom = UInt32(Date().timeIntervalSince1970) + 600
        XCTAssertEqual(try failure(future), .certificateExpired)
        var unknown = FakeResponder()
        unknown.version = 1
        XCTAssertEqual(try failure(unknown), .wrongPool)
    }

    func testRefusesChangedBytes() throws {
        for position in [0, 70, 150, 233] {
            XCTAssertNotNil(try failure(FakeResponder()) { $0[position] ^= 1 }, "\(position)")
        }
        XCTAssertEqual(try failure(FakeResponder()) { $0.removeLast() }, .broken)
    }

    func testCipherRefusesRepeatedMessage() throws {
        let key = SymmetricKey(size: .bits256)
        var send = NoiseCipher(key: key), receive = NoiseCipher(key: key)
        let message = try send.seal(Data([1, 2, 3]))
        XCTAssertEqual(try receive.open(message), Data([1, 2, 3]))
        XCTAssertThrowsError(try receive.open(message))
    }

    /// Test vector from the Stratum V2 specification, 4.7.1.
    func testPoolKeyFromSpecification() throws {
        let text = "9bXiEd8boQVhq7WddEcERUL5tyyJVFYdU8th3HfbNXK3Yw6GRXh"
        let bytes: [UInt8] = [118, 99, 112, 0, 151, 156, 28, 17, 175, 12, 48, 11, 205, 140, 127, 228, 134, 16,
                              252, 233, 185, 193, 30, 61, 174, 227, 90, 224, 176, 138, 116, 85]
        XCTAssertEqual(PoolKey(text)?.xOnly, Data(bytes))
        XCTAssertEqual(PoolKey("  \(text)\n")?.xOnly, Data(bytes))
        XCTAssertNil(PoolKey(text.replacingOccurrences(of: "9bX", with: "9bY")))
        XCTAssertNil(PoolKey(""))
        XCTAssertNil(PoolKey("0OIl"))
        XCTAssertNil(PoolKey(String(repeating: "9", count: 5000)))
    }

    func testPoolLink() {
        let link = PoolLink(" stratum2+tcp://192.168.1.20:3336/9auq\n")
        XCTAssertEqual(link?.host, "192.168.1.20")
        XCTAssertEqual(link?.port, 3336)
        XCTAssertEqual(link?.key, "9auq")
        XCTAssertNil(PoolLink("stratum+tcp://pool.local:3335")?.key)
        for text in ["192.168.1.20", "pool.local", "", "http://pool.local/x", "stratum2+tcp://"] {
            XCTAssertNil(PoolLink(text), text)
        }
    }
}
