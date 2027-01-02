import Foundation

/// How fast the GPU works. The efficiency cores run all the time at every
/// level, they need hardly any power.
public enum Intensity: String, CaseIterable, Sendable {
    case gentle, balanced, full

    /// Part of its full speed the GPU should reach, nil for all of it. Measured
    /// on an M4: above `balanced` the clock goes up to the maximum.
    var gpuShare: Double? {
        switch self {
        case .gentle: 0.42
        case .balanced: 0.53
        case .full: nil
        }
    }
}

public struct MinerStats: Equatable, Sendable {
    public var hashRate = 0.0
    public var accepted = 0
    public var rejected = 0
    public var blocks = 0
    public var bestDifficulty = 0.0
    public var lastError: String?
    public init() {}
}

/// Connects pool, GPU and efficiency cores for exactly one mining session: one
/// `start`, one `stop`. After `stop` only the current batches finish (~50 ms);
/// a share found there still goes to the pool before the connection closes.
public final class MinerEngine: @unchecked Sendable {
    /// Around 50 ms on an efficiency core.
    private static let cpuBatch = 1 << 19
    private static let hashesPerDifficulty = 4_294_967_296.0
    private static let secondsPerShare = 10.0
    private static let typicalHashRate = 100e6

    /// Called on a background thread.
    public var onStats: ((MinerStats) -> Void)?
    public var onConnection: ((ConnectionState) -> Void)?

    private let gpu: GPUHasher
    private let client: PoolClient
    private let condition = NSCondition()
    private var work: Work?
    private var intensity: Intensity
    private var running = false
    private var started = false
    private var stats = MinerStats()
    private var meter = RateMeter()

    /// `difficulty` is for tests only; otherwise it follows the chosen level.
    public init(pool: PoolSettings, intensity: Intensity, difficulty: Double? = nil) throws {
        gpu = try GPUHasher()
        self.intensity = intensity
        let suggested = difficulty
            ?? Self.typicalHashRate * (intensity.gpuShare ?? 1) * Self.secondsPerShare / Self.hashesPerDifficulty
        client = PoolClient.make(settings: pool, suggestedDifficulty: suggested)
        client.onWork = { [weak self] in self?.setWork($0) }
        client.onState = { [weak self] in self?.onConnection?($0) }
        client.onShareResult = { [weak self] share, ok, error in self?.record(share, ok: ok, error: error) }
    }

    public func start() {
        guard startWorkers(finish: client.finish) else { return }
        client.start()
    }

    /// For measuring only: same load, made-up job, no pool.
    func startOffline() {
        let params: [Any] = ["0", String(repeating: "00", count: 32), "00", "00", [String](),
                             "20000000", "1d00ffff", "5f49ab29", true]
        setWork(StratumJob(params: params).map {
            Work(job: $0, extranonce1: Data(count: 4), extranonce2Size: 4, difficulty: 1e6,
                 versionMask: 0x1fffe000, session: -1)
        })
        _ = startWorkers {}
    }

    private func startWorkers(finish: @escaping () -> Void) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !started else { return false }
        started = true
        running = true
        let workers = DispatchGroup()
        spawn("gpu", .utility, workers) { $0.gpuLoop() }
        for number in 0..<CPUHasher.workerCount {
            // .background: macOS runs this class on efficiency cores only.
            spawn("cpu\(number)", .background, workers) { $0.cpuLoop() }
        }
        workers.notify(queue: .global(qos: .utility), execute: finish)
        return true
    }

    private func spawn(_ name: String, _ quality: QualityOfService, _ group: DispatchGroup,
                       _ body: @escaping (MinerEngine) -> Void) {
        group.enter()
        let thread = Thread { [self] in
            body(self)
            group.leave()
        }
        thread.name = "satoshiminer.\(name)"
        thread.qualityOfService = quality
        thread.start()
    }

    public func stop() {
        condition.lock()
        running = false
        condition.broadcast()
        condition.unlock()
    }

    public func setIntensity(_ value: Intensity) {
        condition.lock()
        intensity = value
        condition.unlock()
    }

    private func setWork(_ new: Work?) {
        condition.lock()
        work = new
        condition.broadcast()
        condition.unlock()
    }

    private func gpuLoop() {
        var current: Work?
        var rolls: [UInt32] = [0]
        var heads: [Data] = []
        var target = Target(difficulty: 1)
        var extranonce2: UInt64 = 0
        var word: UInt32 = 0
        var pace = GPUPace()

        while let (next, share) = waitForWork() {
            if next != current {
                current = next
                extranonce2 = UInt64.random(in: 0...UInt64.max)
                word = 0
                target = Target(difficulty: next.difficulty)
                rolls = next.job.versionRolls(mask: next.versionMask, count: GPUHasher.lanes)
                heads = rolls.map { Self.workHeader(next, extranonce2, $0) }
            }
            Self.sleepPrecisely(pace.delay(share: share, at: Self.now))
            let begin = Self.now
            let count = min(max(pace.nextBatch(share: share, at: begin) / heads.count, 1), Int(UInt32.max - word) + 1)
            do {
                for hit in try gpu.scan(headers: heads, target: target, startWord: word, count: count) {
                    report(hit.nonce, work: next, extranonce2: extranonce2,
                           versionBits: rolls[hit.lane], header: heads[hit.lane])
                }
            } catch {
                fail(error)
                pause(5)
                continue
            }
            pace.finished(count * heads.count, in: Self.now - begin, share: share)
            let (sum, overflow) = word.addingReportingOverflow(UInt32(truncatingIfNeeded: count))
            word = sum
            if overflow {
                extranonce2 &+= 1
                heads = rolls.map { Self.workHeader(next, extranonce2, $0) }
            }
            countHashes(count * heads.count)
        }
    }

    /// Every efficiency core searches on its own, in its own random range.
    private func cpuLoop() {
        var current: Work?
        var head = Data()
        var target = Target(difficulty: 1)
        var extranonce2: UInt64 = 0
        var word: UInt32 = 0

        while let (next, _) = waitForWork() {
            // `word` is 0 at the start and again once all nonces are used up.
            if next != current || word == 0 {
                current = next
                extranonce2 = UInt64.random(in: 0...UInt64.max)
                word = 0
                target = Target(difficulty: next.difficulty)
                head = Self.workHeader(next, extranonce2, 0)
            }
            for nonce in CPUHasher.scan(header: head, target: target, startWord: word, count: Self.cpuBatch) {
                report(nonce, work: next, extranonce2: extranonce2, versionBits: 0, header: head)
            }
            word &+= UInt32(Self.cpuBatch)
            countHashes(Self.cpuBatch)
        }
    }

    private static func extranonceBytes(_ value: UInt64, size: Int) -> Data {
        let bytes = withUnsafeBytes(of: value.littleEndian) { Data($0.prefix(size)) }
        return bytes + Data(count: size - bytes.count)
    }

    private static func workHeader(_ work: Work, _ extranonce2: UInt64, _ versionBits: UInt32) -> Data {
        work.job.header(extranonce1: work.extranonce1,
                        extranonce2: extranonceBytes(extranonce2, size: work.extranonce2Size),
                        versionBits: versionBits)
    }

    private func waitForWork() -> (Work, Double?)? {
        condition.lock()
        defer { condition.unlock() }
        while running && work == nil { condition.wait() }
        guard running, let work else { return nil }
        return (work, intensity.gpuShare)
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Ordinary timers are too coarse for the milliseconds between two batches.
    private static func sleepPrecisely(_ seconds: TimeInterval) {
        guard seconds > 0 else { return }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        mach_wait_until(mach_absolute_time() + UInt64(seconds * 1e9 * Double(base.denom) / Double(base.numer)))
    }

    private func pause(_ seconds: TimeInterval) {
        condition.lock()
        defer { condition.unlock() }
        let end = Date().addingTimeInterval(seconds)
        while running, condition.wait(until: end) {}
    }

    private func report(_ nonce: UInt32, work: Work, extranonce2: UInt64,
                        versionBits: UInt32, header head: Data) {
        let hash = sha256d(header(head, nonce: nonce))
        client.submit(Share(jobID: work.job.id,
                            extranonce2: Self.extranonceBytes(extranonce2, size: work.extranonce2Size),
                            time: work.job.time, nonce: nonce,
                            versionBits: work.versionMask == 0 ? nil : versionBits,
                            version: work.job.version ^ versionBits,
                            difficulty: difficulty(ofHash: hash),
                            isBlock: Target(bits: work.job.bits).isMet(byHash: hash)),
                      session: work.session)
    }

    private func update(_ change: (inout MinerStats) -> Void) {
        condition.lock()
        change(&stats)
        let copy = stats
        condition.unlock()
        onStats?(copy)
    }

    private func countHashes(_ count: Int) {
        condition.lock()
        let rate = meter.add(count, at: Date().timeIntervalSinceReferenceDate)
        condition.unlock()
        if let rate { update { $0.hashRate = rate } }
    }

    private func record(_ share: Share, ok: Bool, error: String?) {
        update {
            if ok {
                $0.accepted += 1
                $0.bestDifficulty = max($0.bestDifficulty, share.difficulty)
                if share.isBlock { $0.blocks += 1 }
            } else {
                $0.rejected += 1
                $0.lastError = error
            }
        }
    }

    private func fail(_ error: Error) {
        update { $0.lastError = error.localizedDescription }
    }
}
