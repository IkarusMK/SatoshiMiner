import Foundation

/// Spreads the GPU's work evenly over time, the way a game does at a fixed
/// frame rate. macOS then runs the GPU at a low clock and voltage, where a hash
/// costs less than half the energy. Long batches with pauses in between make it
/// run at the highest clock instead.
struct GPUPace {
    /// Time from one paced batch to the next. Longer periods push the clock up.
    static let period = 0.002
    /// How long the GPU runs at full speed first, to learn what it can do.
    private static let learningSeconds = 0.6
    private static let fullBatchSeconds = 0.05
    private static let fullBatchRange = Double(1 << 18) ... Double(1 << 28)

    private var learned = 0.0
    private var speed: Double?
    private var fullBatch = fullBatchRange.lowerBound
    private var last: TimeInterval?

    private var isLearning: Bool { learned < Self.learningSeconds }

    /// Seconds to wait before the next batch.
    func delay(share: Double?, at now: TimeInterval) -> TimeInterval {
        guard share != nil, !isLearning, let last else { return 0 }
        return min(max(last + Self.period - now, 0), Self.period)
    }

    /// Hashes for the batch that starts now. `share` is the part of its full
    /// speed the GPU should reach, nil means all of it.
    mutating func nextBatch(share: Double?, at now: TimeInterval) -> Int {
        defer { last = now }
        guard let share, !isLearning, let speed else { return Int(fullBatch) }
        // Lost time is made up for by one period at most.
        let elapsed = min(max(now - (last ?? now), Self.period), 2 * Self.period)
        return max(Int(speed * share * elapsed), 1)
    }

    /// Reports a finished batch. Only full-speed batches teach the speed: paced
    /// ones run at a lower clock.
    mutating func finished(_ hashes: Int, in seconds: TimeInterval, share: Double?) {
        guard isLearning || share == nil else { return }
        let seconds = max(seconds, 0.0001)
        learned += seconds
        speed = Double(hashes) / seconds
        let ideal = Double(hashes) * Self.fullBatchSeconds / seconds
        fullBatch = min(max(ideal, Self.fullBatchRange.lowerBound), Self.fullBatchRange.upperBound)
    }
}
