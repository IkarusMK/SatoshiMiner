import Foundation
import Network

public struct PoolSettings: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var address: String
    public var worker: String

    public init(host: String, port: UInt16, address: String, worker: String) {
        self.host = host
        self.port = port
        self.address = address
        self.worker = worker
    }

    var user: String { "\(address).\(worker)" }
}

/// Everything GPU and CPU need to start hashing.
struct Work: Equatable {
    let job: StratumJob
    let extranonce1: Data
    let extranonce2Size: Int
    let difficulty: Double
    /// Which version bits we may change (BIP 310); 0 = none.
    let versionMask: UInt32
    let session: Int
}

public enum ConnectionState: Equatable, Sendable {
    case disconnected, connecting, waitingForWork, ready
    case failed(String)
}

/// Connection to the pool. Runs entirely on `queue`, reports through the
/// callbacks and reconnects by itself after an interruption.
final class StratumClient {
    /// The pool sends work at least every minute. If it stays silent for
    /// longer, the line is dead, even if TCP has not noticed yet.
    private static let silenceLimit: TimeInterval = 180
    private static let retryDelays: [TimeInterval] = [2, 5, 15, 30, 60]
    /// The bits BIP 320 reserves for version rolling.
    private static let versionBits: UInt32 = 0x1fffe000
    private static let finishLimit: TimeInterval = 10
    private static let agent = "SatoshiMiner/1.0"

    var onWork: ((Work?) -> Void)?
    var onState: ((ConnectionState) -> Void)?
    var onShareResult: ((Share, Bool, String?) -> Void)?

    private let queue = DispatchQueue(label: "satoshiminer.stratum")
    private let settings: PoolSettings
    private let suggestedDifficulty: Double
    private var connection: NWConnection?
    private var buffer = LineBuffer(limit: 4_000_000)
    private var session = 0
    private var nextID = 1
    private var subscribeID = 0
    private var authorizeID = 0
    private var pendingShares: [Int: Share] = [:]
    private var extranonce: (Data, Int)?
    private var difficulty: Double?
    private var versionMask: UInt32 = 0
    private var job: StratumJob?
    private var authorized = false
    private var lastMessage = Date()
    private var watchdog: DispatchSourceTimer?
    private var attempt = 0
    private var stopped = true
    private var finishing = false

    init(settings: PoolSettings, suggestedDifficulty: Double) {
        self.settings = settings
        self.suggestedDifficulty = suggestedDifficulty
    }

    func start() {
        queue.async { [self] in
            guard stopped else { return }
            stopped = false
            connect()
        }
    }

    /// Closes the connection once every share has been answered.
    func finish() {
        queue.async { [self] in
            finishing = true
            closeIfDone()
            queue.asyncAfter(deadline: .now() + Self.finishLimit) { [self] in close() }
        }
    }

    private func closeIfDone() {
        if finishing, pendingShares.isEmpty { close() }
    }

    private func close() {
        guard !stopped else { return }
        stopped = true
        reset()
        onState?(.disconnected)
    }

    func submit(_ share: Share, session shareSession: Int) {
        queue.async { [self] in
            // After reconnecting there is a new extranonce1; the pool cannot
            // match shares from the old session any more.
            guard shareSession == session, connection != nil else {
                onShareResult?(share, false, String(localized: "The connection was lost"))
                return
            }
            let id = takeID()
            pendingShares[id] = share
            send(StratumRequest.submit(id: id, user: settings.user, share: share))
        }
    }

    // MARK: - Connection

    private func connect() {
        guard !stopped, let port = NWEndpoint.Port(rawValue: settings.port) else { return }
        reset()
        onState?(.connecting)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.connectionTimeout = 10
        let new = NWConnection(host: NWEndpoint.Host(settings.host), port: port,
                               using: NWParameters(tls: nil, tcp: tcp))
        connection = new
        new.stateUpdateHandler = { [weak self, weak new] state in
            guard let self, let new, new === self.connection else { return }
            switch state {
            case .ready: self.handshake()
            case .waiting(let error), .failed(let error): self.retry(error.localizedDescription)
            default: break
            }
        }
        new.start(queue: queue)
        receive(on: new)
        startWatchdog()
    }

    private func reset() {
        watchdog?.cancel()
        watchdog = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        session += 1
        buffer = LineBuffer(limit: buffer.limit)
        extranonce = nil
        difficulty = nil
        versionMask = 0
        job = nil
        authorized = false
        let lost = pendingShares.values
        pendingShares = [:]
        lost.forEach { onShareResult?($0, false, String(localized: "The pool did not answer")) }
        onWork?(nil)
    }

    private func retry(_ reason: String) {
        guard !stopped else { return }
        reset()
        onState?(.failed(reason))
        let delay = Self.retryDelays[min(attempt, Self.retryDelays.count - 1)]
        attempt += 1
        let expected = session
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.session == expected else { return }
            self.connect()
        }
    }

    private func startWatchdog() {
        lastMessage = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastMessage) > Self.silenceLimit else { return }
            self.retry(String(localized: "The pool stopped responding"))
        }
        timer.resume()
        watchdog = timer
    }

    private func receive(on current: NWConnection) {
        current.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, current === self.connection else { return }
            if let data, !data.isEmpty {
                self.lastMessage = Date()
                do {
                    try self.buffer.append(data).forEach { line in
                        if current === self.connection { self.handle(StratumMessage.parse(line)) }
                    }
                } catch {
                    return self.retry(error.localizedDescription)
                }
            }
            guard current === self.connection else { return }
            if done || error != nil {
                return self.retry(error?.localizedDescription ?? String(localized: "The pool closed the connection"))
            }
            self.receive(on: current)
        }
    }

    // MARK: - Protocol

    private func takeID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func handshake() {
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
            } else if let share = pendingShares.removeValue(forKey: id) {
                onShareResult?(share, ok, error)
                closeIfDone()
            }
        default:
            break
        }
    }

    private func publishWork() {
        guard authorized, let job, let extranonce, let difficulty else { return }
        attempt = 0
        onState?(.ready)
        onWork?(Work(job: job, extranonce1: extranonce.0, extranonce2Size: extranonce.1,
                     difficulty: difficulty, versionMask: versionMask, session: session))
    }
}
