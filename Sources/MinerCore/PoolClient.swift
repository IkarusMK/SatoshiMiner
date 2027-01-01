import Foundation
import Network

public struct PoolSettings: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var address: String
    public var worker: String
    /// With a key the connection uses Stratum V2, without one Stratum V1.
    public var key: PoolKey?

    public init(host: String, port: UInt16, address: String, worker: String, key: PoolKey? = nil) {
        self.host = host
        self.port = port
        self.address = address
        self.worker = worker
        self.key = key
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

/// Connection to the pool, without the language spoken on it. Runs entirely on
/// `queue`, reports through the callbacks and reconnects by itself after an
/// interruption. `StratumClient` speaks V1, `StratumV2Client` speaks V2.
class PoolClient {
    private static let retryDelays: [TimeInterval] = [2, 5, 15, 30, 60]
    static let agent = "SatoshiMiner/1.0"

    var onWork: ((Work?) -> Void)?
    var onState: ((ConnectionState) -> Void)?
    var onShareResult: ((Share, Bool, String?) -> Void)?

    let settings: PoolSettings
    let suggestedDifficulty: Double
    private(set) var session = 0
    private(set) var pendingShares: [Int: Share] = [:]
    private let queue = DispatchQueue(label: "satoshiminer.stratum")
    private var connection: NWConnection?
    private var nextID = 1
    private var lastMessage = Date()
    private var watchdog: DispatchSourceTimer?
    private var attempt = 0
    private var stopped = true
    private var finishing = false

    static func make(settings: PoolSettings, suggestedDifficulty: Double) -> PoolClient {
        guard let key = settings.key else {
            return StratumClient(settings: settings, suggestedDifficulty: suggestedDifficulty)
        }
        return StratumV2Client(settings: settings, key: key, suggestedDifficulty: suggestedDifficulty)
    }

    init(settings: PoolSettings, suggestedDifficulty: Double) {
        self.settings = settings
        self.suggestedDifficulty = suggestedDifficulty
    }

    // MARK: - What the protocols fill in

    /// The pool sends something at least this often. If it stays silent for
    /// longer, the line is dead, even if TCP has not noticed yet.
    var silenceLimit: TimeInterval { 180 }
    /// How long to wait for the last answers when stopping.
    var finishLimit: TimeInterval { 10 }
    /// The line is open.
    func opened() throws {}
    func received(_ data: Data) throws {}
    /// The line is closed. Forget everything that belonged to it.
    func cleared() {}
    /// The bytes that hand in a share; nil if that is not possible right now.
    func request(for share: Share, number: Int) throws -> Data? { nil }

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
            queue.asyncAfter(deadline: .now() + finishLimit) { [self] in close() }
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
            do {
                let id = takeID()
                guard shareSession == session, connection != nil, let data = try request(for: share, number: id) else {
                    onShareResult?(share, false, String(localized: "The connection was lost"))
                    return
                }
                pendingShares[id] = share
                send(data)
            } catch {
                retry(error.localizedDescription)
            }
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
            case .ready:
                do { try self.opened() } catch { self.retry(error.localizedDescription) }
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
        cleared()
        let lost = pendingShares.values
        pendingShares = [:]
        lost.forEach { onShareResult?($0, false, String(localized: "The pool did not answer")) }
        onWork?(nil)
    }

    final func retry(_ reason: String) {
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
            guard let self, Date().timeIntervalSince(self.lastMessage) > self.silenceLimit else { return }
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
                    try self.received(data)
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

    // MARK: - Helpers for the protocols

    final func takeID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    final func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    final func publish(_ work: Work?) {
        if work != nil {
            attempt = 0
            onState?(.ready)
        }
        onWork?(work)
    }

    final func finishShare(_ id: Int, ok: Bool, _ error: String?) {
        guard let share = pendingShares.removeValue(forKey: id) else { return }
        onShareResult?(share, ok, error)
        closeIfDone()
    }
}
