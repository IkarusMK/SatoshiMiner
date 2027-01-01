import XCTest
@testable import MinerCore

/// Header of the genesis block: public knowledge, nonce 2083236893.
let genesisHeader = Data(hex: "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617fc81bc3888a51323a9fb8aa4b1e5e4a29ab5f49ffff001d1dac2b7c")!
let genesisNonce: UInt32 = 2_083_236_893

final class HashingTests: XCTestCase {
    func testGenesisHashIsKnownValue() {
        XCTAssertEqual(Data(sha256d(genesisHeader).reversed()).hex,
                       "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f")
    }

    func testTargetForDifficultyOne() {
        XCTAssertEqual(Target(difficulty: 1).bigEndian.hex,
                       "00000000ffff0000000000000000000000000000000000000000000000000000")
    }

    func testTargetScalesWithDifficulty() {
        XCTAssertEqual(Target(difficulty: 65535).bigEndian.hex,
                       "0000000000010000000000000000000000000000000000000000000000000000")
        XCTAssertEqual(Target(difficulty: 0.5).bigEndian.hex,
                       "00000001fffe0000000000000000000000000000000000000000000000000000")
    }

    func testVeryLowDifficultyDoesNotOverflow() {
        XCTAssertEqual(Target(difficulty: 1e-12).bigEndian, Data(repeating: 0xff, count: 32))
    }

    func testTargetFromBits() {
        XCTAssertEqual(Target(bits: 0x1d00ffff), Target(difficulty: 1))
    }

    func testGenesisMeetsItsTargetButNotAHarderOne() {
        let hash = sha256d(genesisHeader)
        XCTAssertTrue(Target(difficulty: 1).isMet(byHash: hash))
        XCTAssertTrue(Target(difficulty: 2536).isMet(byHash: hash))
        XCTAssertFalse(Target(difficulty: 2537).isMet(byHash: hash))
        XCTAssertEqual(difficulty(ofHash: hash), 2536.4, accuracy: 0.1)
    }

    private let easy = Target(difficulty: 0.00001)

    /// Headers that differ only in their version.
    private func headers(_ count: Int) -> [Data] {
        (0..<count).map { Data([1, UInt8($0) << 5]) + genesisHeader.dropFirst(2) }
    }

    /// The same search with CryptoKit, as an independent reference.
    private func expected(_ head: Data, _ words: Range<UInt32>) -> Set<UInt32> {
        Set(words.map(\.byteSwapped).filter { easy.isMet(byHash: sha256d(header(head, nonce: $0))) })
    }

    func testGPUFindsGenesisNonce() throws {
        let gpu = try GPUHasher()
        let start = genesisNonce.byteSwapped &- 500_000 // the way the GPU counts
        for lanes in [1, GPUHasher.lanes] {
            let found = try gpu.scan(headers: headers(lanes), target: Target(difficulty: 1),
                                     startWord: start, count: 1_000_000)
            XCTAssertEqual(found, [.init(lane: 0, nonce: genesisNonce)])
        }
    }

    /// At low difficulty the GPU must return exactly the nonces CryptoKit
    /// finds on every lane: none too many, none missing.
    func testGPUMatchesCryptoKitOnEveryLane() throws {
        let gpu = try GPUHasher()
        for lanes in [1, GPUHasher.lanes] {
            let heads = headers(lanes)
            let found = try gpu.scan(headers: heads, target: easy, startWord: 0, count: 200_000)
            XCTAssertEqual(Set(found).count, found.count)
            for (lane, head) in heads.enumerated() {
                let want = expected(head, 0..<200_000)
                XCTAssertFalse(want.isEmpty)
                XCTAssertEqual(Set(found.filter { $0.lane == lane }.map(\.nonce)), want)
            }
        }
    }

    func testCPUFindsGenesisNonce() throws {
        try XCTSkipIf(CPUHasher.workerCount == 0, "no SHA instructions or efficiency cores")
        XCTAssertEqual(CPUHasher.scan(header: genesisHeader, target: Target(difficulty: 1),
                                      startWord: genesisNonce.byteSwapped &- 500_000, count: 1_000_000),
                       [genesisNonce])
    }

    func testCPUMatchesCryptoKitAndKeepsToItsRange() throws {
        try XCTSkipIf(CPUHasher.workerCount == 0, "no SHA instructions or efficiency cores")
        // Not multiples of four: the last group must not run past the end.
        for range: Range<UInt32> in [0..<200_001, 7..<150_010] {
            let found = CPUHasher.scan(header: genesisHeader, target: easy,
                                       startWord: range.lowerBound, count: range.count)
            XCTAssertEqual(Set(found), expected(genesisHeader, range))
            XCTAssertEqual(Set(found).count, found.count)
        }
    }

    func testRateMeter() {
        var meter = RateMeter()
        XCTAssertNil(meter.add(100, at: 0))
        XCTAssertNil(meter.add(50, at: 0.5))
        XCTAssertEqual(meter.add(50, at: 1), 100)
        var last: Double?
        for second in 2...40 { last = meter.add(300, at: Double(second)) }
        XCTAssertEqual(try XCTUnwrap(last), 300, accuracy: 0.001)
    }
}
