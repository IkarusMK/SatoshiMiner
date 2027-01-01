import Foundation

/// Stratum V1: lines of JSON, not encrypted.
final class StratumClient: PoolClient {
    /// The bits BIP 320 reserves for version rolling.
    private static let versionBits: UInt32 = 0x1fffe000
    private static let longestLine = 4_000_000

    private var buffer = LineBuffer(limit: longestLine)
    private var subscribeID = 0
    private var authorizeID = 0
    private var extranonce: (Data, Int)?
    private var difficulty: Double?
    private var versionMask: UInt32 = 0
    private var job: StratumJob?
    private var authorized = false

    override func cleared() {
        buffer = LineBuffer(limit: Self.longestLine)
        extranonce = nil
        difficulty = nil
        versionMask = 0
        job = nil
        authorized = false
    }

    override func received(_ data: Data) throws {
        let current = session
        // A line can end the connection. The ones after it no longer count.
        for line in try buffer.append(data) where session == current { handle(StratumMessage.parse(line)) }
    }

    override func request(for share: Share, number: Int) -> Data? {
        StratumRequest.submit(id: number, user: settings.user, share: share)
    }

    override func opened() {
        send(StratumRequest.line(id: takeID(), method: "mining.configure", params: [
            ["version-rolling"], ["version-rolling.mask": String(format: "%08x", Self.versionBits)],
        ]))
        subscribeID = takeID()
        send(StratumRequest.line(id: subscribeID, method: "mining.subscribe", params: [Self.agent]))
        send(StratumRequest.line(id: takeID(), method: "mining.suggest_difficulty", params: [suggestedDifficulty]))
        authorizeID = takeID()
        send(StratumRequest.line(id: authorizeID, method: "mining.authorize", params: [settings.user, "x"]))
        onState?(.waitingForWork)
    }

    private func handle(_ message: StratumMessage) {
        switch message {
        case .subscribed(let id, let extranonce1, let size) where id == subscribeID:
            extranonce = (extranonce1, size)
            publishWork()
        case .difficulty(let value):
            // By the protocol this applies from the next job on. The pool
            // checks against it right away though, so use it at once.
            difficulty = value
            publishWork()
        case .versionMask(let mask):
            versionMask = mask & Self.versionBits
            publishWork()
        case .job(let new):
            job = new
            publishWork()
        case .response(let id, let ok, let error):
            if id == authorizeID {
                guard ok else { return retry(String(localized: "The pool rejects the address: \(error ?? "")")) }
                authorized = true
                publishWork()
            } else {
                finishShare(id, ok: ok, error)
            }
        default:
            break
        }
    }

    private func publishWork() {
        guard authorized, let job, let extranonce, let difficulty else { return }
        publish(Work(job: job, extranonce1: extranonce.0, extranonce2Size: extranonce.1,
                     difficulty: difficulty, versionMask: versionMask, session: session))
    }
}
