import Foundation

/// Stratum V2: encrypted, and only with the pool the key belongs to.
final class StratumV2Client: PoolClient {
    private static let hashesPerDifficulty = 4_294_967_296.0
    private static let secondsPerShare = 10.0
    private static let minimumExtranonce: UInt16 = 8
    /// The pool may keep a fee, but not more than this leaves.
    private static let minimumReward = 0.9

    private let key: PoolKey
    private var handshake: NoiseHandshake?
    private var answer = Data()
    private var line: V2Line?
    private var state = V2WorkState()

    init(settings: PoolSettings, key: PoolKey, suggestedDifficulty: Double) {
        self.key = key
        super.init(settings: settings, suggestedDifficulty: suggestedDifficulty)
    }

    /// Without new transactions the pool has nothing to say for a while.
    override var silenceLimit: TimeInterval { 600 }
    /// The pool may collect its answers to shares for up to a minute.
    override var finishLimit: TimeInterval { 65 }

    override func cleared() {
        handshake = nil
        answer = Data()
        line = nil
        state = V2WorkState()
    }

    override func opened() throws {
        let new = try NoiseHandshake()
        handshake = new
        send(new.hello)
    }

    override func received(_ data: Data) throws {
        guard line != nil else { return try receivedAnswer(data) }
        line?.append(data)
        try readMessages()
    }

    private func receivedAnswer(_ data: Data) throws {
        answer += data
        guard let handshake, answer.count >= NoiseHandshake.replySize else { return }
        let (sending, receiving) = try handshake.finish(
            Data(answer.prefix(NoiseHandshake.replySize)), authority: key, now: Date())
        var new = V2Line(sending: sending, receiving: receiving)
        new.append(Data(answer.dropFirst(NoiseHandshake.replySize)))
        line = new
        self.handshake = nil
        try sendSealed(V2Request.setupConnection(host: settings.host, port: settings.port, vendor: Self.agent))
        try readMessages()
    }

    /// Stops as soon as a message has ended the connection.
    private func readMessages() throws {
        while let (type, payload) = try line?.next() { try handle(V2Message.parse(type: type, payload)) }
    }

    private func sendSealed(_ frame: Data) throws {
        guard let sealed = try line?.seal(frame) else { return }
        send(sealed)
    }

    private func handle(_ message: V2Message) throws {
        switch message {
        case .connected:
            try sendSealed(V2Request.openChannel(
                user: settings.user, hashRate: suggestedDifficulty * Self.hashesPerDifficulty / Self.secondsPerShare,
                minimumExtranonce: Self.minimumExtranonce))
            onState?(.waitingForWork)
        case .refused(let reason):
            retry(String(localized: "The pool refuses: \(reason)"))
        case .closed(let id, _) where id == state.channelID:
            retry(String(localized: "The pool closed the connection"))
        case .reconnect:
            // Always back to the address from the settings.
            retry(String(localized: "The pool closed the connection"))
        case .sharesAccepted(let id, let last) where id == state.channelID:
            pendingShares.keys.filter { $0 <= Int(last) }.sorted().forEach { finishShare($0, ok: true, nil) }
        case .shareRejected(let id, let number, let reason) where id == state.channelID:
            finishShare(Int(number), ok: false, reason)
        default:
            guard state.apply(message) else { return }
            let work = state.work(session: session)
            guard try work == nil || paysUs() else {
                return retry(String(localized: "The pool would pay a block to a different address."))
            }
            publish(work)
        }
    }

    /// A V2 pool that does not understand the address keeps the block for
    /// itself and says nothing. The job shows where the reward goes.
    private func paysUs() throws -> Bool {
        guard let address = BitcoinAddress(settings.address) else { return false }
        return try state.rewardShare(of: address.script) >= Self.minimumReward
    }

    override func request(for share: Share, number: Int) throws -> Data? {
        guard let channel = state.channelID, let job = UInt32(share.jobID) else { return nil }
        return try line?.seal(V2Request.submit(
            channel: channel, number: UInt32(truncatingIfNeeded: number), job: job, share: share))
    }
}
