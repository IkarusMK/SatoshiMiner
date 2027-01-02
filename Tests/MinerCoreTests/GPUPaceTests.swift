import XCTest
@testable import MinerCore

final class GPUPaceTests: XCTestCase {
    /// Runs the pace against a made-up GPU that hashes `speed` per second.
    private func run(_ pace: inout GPUPace, share: Double?, speed: Double, seconds: Double,
                     from begin: Double = 0) -> (hashes: Double, longest: Double) {
        var now = begin, hashes = 0.0, longest = 0.0
        while now < begin + seconds {
            now += pace.delay(share: share, at: now)
            let batch = pace.nextBatch(share: share, at: now)
            let time = Double(batch) / speed
            now += time
            longest = max(longest, time)
            hashes += Double(batch)
            pace.finished(batch, in: time, share: share)
        }
        return (hashes, longest)
    }

    func testKeepsTheChosenShareInShortBatches() {
        for speed in [100e6, 480e6, 3000e6] {
            var pace = GPUPace()
            _ = run(&pace, share: 0.5, speed: speed, seconds: 2)
            let result = run(&pace, share: 0.5, speed: speed, seconds: 5, from: 2)
            XCTAssertEqual(result.hashes / 5 / speed, 0.5, accuracy: 0.02)
            XCTAssertLessThan(result.longest, 2 * GPUPace.period)
        }
    }
    func testFullSpeedNeverWaits() {
        var pace = GPUPace()
        XCTAssertEqual(run(&pace, share: nil, speed: 480e6, seconds: 5).hashes / 5 / 480e6, 1, accuracy: 0.02)
    }
    /// After a break (sleep, busy GPU) the missed work is not made up for.
    func testDoesNotCatchUpAfterABreak() {
        var pace = GPUPace()
        _ = run(&pace, share: 0.5, speed: 480e6, seconds: 2)
        XCTAssertLessThanOrEqual(Double(pace.nextBatch(share: 0.5, at: 1000)) / 480e6, GPUPace.period * 1.01)
    }
    func testLevelsGetFaster() {
        XCTAssertLessThan(Intensity.gentle.gpuShare!, Intensity.balanced.gpuShare!)
        XCTAssertNil(Intensity.full.gpuShare)
    }
}
