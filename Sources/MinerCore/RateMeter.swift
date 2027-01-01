import Foundation

/// Hash rate over the last 15 seconds, at most one value per second.
struct RateMeter {
    private static let window: TimeInterval = 15
    private static let interval: TimeInterval = 1
    private var total = 0
    private var marks: [(time: TimeInterval, total: Int)] = []

    /// Counts along and returns a new value once one is due.
    mutating func add(_ count: Int, at now: TimeInterval) -> Double? {
        guard let last = marks.last else {
            // The first batch ran before the first mark, so it does not count.
            marks = [(now, total)]
            return nil
        }
        total += count
        guard now - last.time >= Self.interval else { return nil }
        marks.append((now, total))
        while marks.count > 2, now - marks[0].time > Self.window { marks.removeFirst() }
        return Double(total - marks[0].total) / (now - marks[0].time)
    }
}
