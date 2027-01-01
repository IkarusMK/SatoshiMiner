import CryptoKit
import XCTest
@testable import MinerCore

final class StratumV2Tests: XCTestCase {
    private let previousHash = Data((0..<32).map { UInt8($0) })
    private let channel = V2Channel(id: 7, groupID: 1, target: Data(repeating: 0xff, count: 28) + Data(count: 4),
                                    extranoncePrefix: Data([0xaa, 0xbb]), extranonceSize: 16)

    private func job(_ id: UInt32, time: UInt32? = nil, rolling: Bool = true) -> V2Job {
        V2Job(id: id, startTime: time, version: 0x20000000, isVersionRollingAllowed: rolling,
              branches: [Data(repeating: 0x11, count: 32)], coinbase1: Data([1, 2]), coinbase2: Data([3]))
    }

    private func previous(_ id: UInt32) -> V2Message {
        .previousHash(channel: 1, V2PreviousHash(jobID: id, hash: previousHash, startTime: 1000, bits: 0x1d00ffff))
    }

    private func bytes(_ parts: Any...) -> Data {
        parts.reduce(into: Data()) { data, part in
            switch part {
            case let value as UInt8: data.append(value)
            case let value as UInt16: data.appendLittleEndian(value)
            case let value as UInt32: data.appendLittleEndian(value)
            case let value as Data: data.append(value)
            default: XCTFail("\(part)")
            }
        }
    }

    // MARK: - Messages

    func testParsesJob() throws {
        let branch = Data(repeating: 0x11, count: 32)
        let common = bytes(UInt32(0x20000000), UInt8(1), UInt8(1), branch, UInt16(2), Data([1, 2]), UInt16(1), Data([3]))
        XCTAssertEqual(try V2Message.parse(type: 0x1f, bytes(UInt32(7), UInt32(9), UInt8(0), common)),
                       .job(channel: 7, job(9)))
        XCTAssertEqual(try V2Message.parse(type: 0x1f, bytes(UInt32(7), UInt32(9), UInt8(1), UInt32(55), common)),
                       .job(channel: 7, job(9, time: 55)))
    }

    func testParsesChannelAndAnswers() throws {
        XCTAssertEqual(try V2Message.parse(type: 0x14, bytes(
            UInt32(1), UInt32(7), channel.target, UInt16(16), UInt8(2), Data([0xaa, 0xbb]), UInt32(1))), .channelOpened(channel))
        XCTAssertEqual(try V2Message.parse(type: 0x1c, bytes(UInt32(7), UInt32(12), UInt32(3), Data(count: 8))),
                       .sharesAccepted(channel: 7, upTo: 12))
        XCTAssertEqual(try V2Message.parse(type: 0x1d, bytes(UInt32(7), UInt32(12), UInt8(2), Data("no".utf8))),
                       .shareRejected(channel: 7, number: 12, "no"))
        XCTAssertEqual(try V2Message.parse(type: 0x7f, Data()), .other)
    }

    func testRefusesShortMessages() {
        for type: UInt8 in [0x01, 0x02, 0x12, 0x14, 0x18, 0x19, 0x1c, 0x1d, 0x1f, 0x20, 0x21] {
            XCTAssertThrowsError(try V2Message.parse(type: type, Data([1, 2, 3])), "\(type)")
        }
    }

    func testRefusesImpossibleExtranonce() {
        XCTAssertThrowsError(try V2Message.parse(type: 0x14, bytes(
            UInt32(1), UInt32(7), channel.target, UInt16(65535), UInt8(0), UInt32(1))))
    }

    func testSubmitFrame() {
        let share = Share(jobID: "9", extranonce2: Data([5, 6]), time: 3, nonce: 2, versionBits: 0x2000,
                          version: 0x20002000, difficulty: 1, isBlock: false)
        XCTAssertEqual(V2Request.submit(channel: 7, number: 1, job: 9, share: share).hex,
                       "00801b1b0000" + "07000000" + "01000000" + "09000000" + "02000000" + "03000000" + "00200020" + "020506")
    }

    // MARK: - Work

    private func opened() -> V2WorkState {
        var state = V2WorkState()
        XCTAssertFalse(state.apply(.channelOpened(channel)))
        return state
    }

    func testFutureJobStartsWithPreviousHash() throws {
        var state = opened()
        XCTAssertFalse(state.apply(.job(channel: 7, job(1))))
        XCTAssertNil(state.work(session: 0))
        XCTAssertTrue(state.apply(previous(1)))
        let work = try XCTUnwrap(state.work(session: 3))
        XCTAssertEqual(work.session, 3)
        XCTAssertEqual(work.extranonce2Size, 16)
        XCTAssertEqual(work.versionMask, 0x1fffe000)
        let extra = Data(count: 16)
        let head = work.job.header(extranonce1: work.extranonce1, extranonce2: extra)
        XCTAssertEqual(head[4..<36], previousHash)  // V2 sends it in header order
        let coinbase = sha256d(Data([1, 2, 0xaa, 0xbb]) + extra + Data([3]))
        XCTAssertEqual(head[36..<68], sha256d(coinbase + Data(repeating: 0x11, count: 32)))
        XCTAssertEqual(head[68..<72].hex, "e8030000")
    }

    func testNewBlockEndsOldWork() {
        var state = opened()
        _ = state.apply(.job(channel: 7, job(1)))
        _ = state.apply(previous(1))
        XCTAssertTrue(state.apply(previous(99)))
        XCTAssertNil(state.work(session: 0))
    }

    func testTargetCountsFromTheNextJobOn() throws {
        var state = opened()
        _ = state.apply(.job(channel: 7, job(1)))
        _ = state.apply(previous(1))
        let before = try XCTUnwrap(state.work(session: 0)).difficulty
        XCTAssertEqual(before, 1, accuracy: 1e-4)
        XCTAssertFalse(state.apply(.target(channel: 7, Data(repeating: 0xff, count: 27) + Data(count: 5))))
        XCTAssertEqual(state.work(session: 0)?.difficulty, before)
        XCTAssertTrue(state.apply(.job(channel: 1, job(2, time: 1001))))
        XCTAssertEqual(try XCTUnwrap(state.work(session: 0)).difficulty, 256, accuracy: 0.1)
    }

    func testTargetIsNeverRoundedUp() throws {
        for _ in 0..<200 {
            let target = Data((0..<28).map { _ in UInt8.random(in: 0...255) }) + Data(count: 4)
            var state = V2WorkState()
            _ = state.apply(.channelOpened(V2Channel(id: 7, groupID: 1, target: target,
                                                     extranoncePrefix: Data(), extranonceSize: 8)))
            _ = state.apply(.job(channel: 7, job(1)))
            _ = state.apply(previous(1))
            let used = Target(difficulty: try XCTUnwrap(state.work(session: 0)).difficulty)
            XCTAssertFalse(Data(target.reversed()).lexicographicallyPrecedes(used.bigEndian), target.hex)
        }
    }

    func testWithoutPermissionTheVersionStays() throws {
        var state = opened()
        _ = state.apply(.job(channel: 7, job(1, rolling: false)))
        _ = state.apply(previous(1))
        XCTAssertEqual(state.work(session: 0)?.versionMask, 0)
    }

    /// Bitcoin Core may set bits itself. The others stay free for the GPU.
    func testRollsOnlyBitsTheJobLeavesAtZero() throws {
        var state = opened()
        _ = state.apply(.job(channel: 7, V2Job(id: 1, startTime: nil, version: 0x30002000, isVersionRollingAllowed: true,
                                              branches: [], coinbase1: Data(), coinbase2: Data())))
        _ = state.apply(previous(1))
        let work = try XCTUnwrap(state.work(session: 0))
        let rolls = work.job.versionRolls(mask: work.versionMask, count: 4)
        XCTAssertEqual(Set(rolls).count, 4)
        XCTAssertTrue(rolls.allSatisfy { $0 & 0x30002000 == 0 })
    }

    func testIgnoresOtherChannels() {
        var state = opened()
        XCTAssertFalse(state.apply(.job(channel: 8, job(1))))
        _ = state.apply(previous(1))
        XCTAssertNil(state.work(session: 0))
    }

    // MARK: - Encrypted frames

    private func line() -> (V2Line, NoiseCipher) {
        let key = SymmetricKey(size: .bits256)
        return (V2Line(sending: NoiseCipher(key: key), receiving: NoiseCipher(key: key)), NoiseCipher(key: key))
    }

    func testFramesArriveInAnyPieces() throws {
        var (line, pool) = line()
        let payload = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })  // more than one block
        var wire = Data()
        for body in [Data([9]), payload, Data()] {
            let size = withUnsafeBytes(of: UInt32(body.count).littleEndian) { Data($0.prefix(3)) }
            wire += try pool.seal(Data([0, 0, 0x1f]) + size)
            for start in stride(from: 0, to: body.count, by: 65_519) {
                wire += try pool.seal(body[start..<min(start + 65_519, body.count)])
            }
        }
        var received: [Data] = []
        for start in stride(from: 0, to: wire.count, by: 1_000) {
            line.append(wire[start..<min(start + 1_000, wire.count)])
            while let message = try line.next() { received.append(message.payload) }
        }
        XCTAssertEqual(received, [Data([9]), payload, Data()])
    }

    func testRefusesGiantFrames() throws {
        var (line, pool) = line()
        line.append(try pool.seal(Data([0, 0, 0x1f, 0xff, 0xff, 0xff])))
        XCTAssertThrowsError(try line.next())
    }
}
