import XCTest
@testable import MinerCore

final class StratumTests: XCTestCase {
    private let notify = #"{"id":null,"method":"mining.notify","params":["1a","000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f","aabb","ccdd",["1111111111111111111111111111111111111111111111111111111111111111"],"20000000","1d00ffff","5f49ab29",true]}"#

    private func parsedJob() throws -> StratumJob {
        guard case .job(let job) = StratumMessage.parse(notify) else {
            throw XCTSkip("no job recognised")
        }
        return job
    }

    func testParsesNotify() throws {
        guard case .job(let job) = StratumMessage.parse(notify) else { return XCTFail() }
        XCTAssertEqual(job.id, "1a")
        XCTAssertEqual(job.version, 0x20000000)
        XCTAssertEqual(job.bits, 0x1d00ffff)
        XCTAssertEqual(job.time, 0x5f49ab29)
        XCTAssertTrue(job.cleanJobs)
    }

    /// public-pool sends numbers without leading zeros (toString(16)).
    func testAcceptsNumbersWithoutLeadingZeros() {
        let line = notify.replacingOccurrences(of: "\"20000000\"", with: "\"4\"")
        guard case .job(let job) = StratumMessage.parse(line) else { return XCTFail() }
        XCTAssertEqual(job.version, 4)
    }

    func testParsesDifficultyAndResults() {
        XCTAssertEqual(StratumMessage.parse(#"{"id":null,"method":"mining.set_difficulty","params":[0.25]}"#),
                       .difficulty(0.25))
        XCTAssertEqual(StratumMessage.parse(#"{"id":4,"error":null,"result":true}"#),
                       .response(id: 4, ok: true, error: nil))
        XCTAssertEqual(StratumMessage.parse(#"{"id":5,"result":null,"error":[23,"Difficulty too low",""]}"#),
                       .response(id: 5, ok: false, error: "Difficulty too low"))
        XCTAssertEqual(StratumMessage.parse(#"{"id":1,"error":null,"result":[[["mining.notify","57a6f098"]],"57a6f098",4]}"#),
                       .subscribed(id: 1, extranonce1: Data(hex: "57a6f098")!, extranonce2Size: 4))
    }

    func testRejectsGarbage() {
        for line in ["", "nope", "[]", "{}",
                     #"{"method":"mining.notify","params":["1"]}"#,
                     #"{"method":"mining.set_difficulty","params":[0]}"#,
                     #"{"method":"mining.set_difficulty","params":[-1]}"#,
                     #"{"id":1,"error":null,"result":[[],"57a6f098",99]}"#] {
            XCTAssertEqual(StratumMessage.parse(line), .unknown, line)
        }
    }

    func testHeaderLayout() throws {
        let job = try parsedJob()
        let head = job.header(extranonce1: Data(hex: "57a6f098")!, extranonce2: Data(hex: "00000001")!)
        XCTAssertEqual(head.count, 80)
        XCTAssertEqual(head.prefix(4).hex, "00000020")
        // The words of prevhash are swapped, 4 bytes each.
        XCTAssertEqual(head[4..<12].hex, "0302010007060504")
        let coinbase = sha256d(Data(hex: "aabb57a6f09800000001ccdd")!)
        let root = sha256d(coinbase + Data(repeating: 0x11, count: 32))
        XCTAssertEqual(head[36..<68].hex, root.hex)
        XCTAssertEqual(head[68..<80].hex, "29ab495fffff001d00000000")
    }

    func testVersionRolling() throws {
        let job = try parsedJob()
        let rolls = job.versionRolls(mask: 0x1fffe000, count: 4)
        XCTAssertEqual(rolls, [0, 0x2000, 0x4000, 0x6000])
        let heads = rolls.map { job.header(extranonce1: Data(), extranonce2: Data(), versionBits: $0) }
        XCTAssertEqual(heads.map { $0.prefix(4).hex }, ["00000020", "00200020", "00400020", "00600020"])
        XCTAssertEqual(Set(heads.map { $0.dropFirst(4) }).count, 1)
    }

    func testNoVersionRollingWithoutPermission() throws {
        let job = try parsedJob()
        XCTAssertEqual(job.versionRolls(mask: 0, count: 4), [0])
        XCTAssertEqual(job.versionRolls(mask: 0x2000, count: 4), [0]) // one bit is not enough for four
        XCTAssertEqual(job.versionRolls(mask: 0x3fffe000, count: 4), [0]) // bit already used by the job
    }

    func testParsesVersionMask() {
        XCTAssertEqual(StratumMessage.parse(#"{"id":1,"error":null,"result":{"version-rolling":true,"version-rolling.mask":"1fffe000"}}"#),
                       .versionMask(0x1fffe000))
        XCTAssertEqual(StratumMessage.parse(#"{"id":null,"method":"mining.set_version_mask","params":["00006000"]}"#),
                       .versionMask(0x6000))
        XCTAssertEqual(StratumMessage.parse(#"{"id":1,"error":null,"result":{"version-rolling":false}}"#), .unknown)
    }

    func testSubmitLineUsesEightDigitHex() throws {
        func params(_ versionBits: UInt32?) throws -> [String]? {
            let share = Share(jobID: "1a", extranonce2: Data(hex: "00000001")!, time: 0x0f49ab29, nonce: 0xab,
                              versionBits: versionBits, version: 0, difficulty: 1, isBlock: false)
            let line = StratumRequest.submit(id: 9, user: "addr.mac", share: share)
            XCTAssertEqual(line.last, 0x0a)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])["params"] as? [String]
        }
        let usual = ["addr.mac", "1a", "00000001", "0f49ab29", "000000ab"]
        XCTAssertEqual(try params(nil), usual)
        XCTAssertEqual(try params(0x2000), usual + ["00002000"])
    }

    func testLineBufferJoinsPartsAndLimitsLength() throws {
        var buffer = LineBuffer(limit: 10)
        XCTAssertEqual(try buffer.append(Data("ab".utf8)), [])
        XCTAssertEqual(try buffer.append(Data("c\nd\n\ne".utf8)), ["abc", "d"])
        XCTAssertThrowsError(try buffer.append(Data(repeating: 65, count: 20)))
    }
}
