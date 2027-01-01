import AppKit
import MinerCore
import Observation
import ServiceManagement

@MainActor
@Observable
final class MinerModel {
    /// How often to check whether mining is allowed. More often while mining,
    /// so the Mac is free at once when someone uses it again.
    private static let checkWhileWaiting: Duration = .seconds(5)
    private static let checkWhileMining: Duration = .milliseconds(250)

    var host: String { didSet { save(host, "host"); restart() } }
    var port: Int { didSet { save(port, "port"); restart() } }
    var address: String { didSet { save(address, "address"); restart() } }
    var idleMinutes: Int { didSet { save(idleMinutes, "idleMinutes") } }
    var intensity: Intensity {
        didSet { save(intensity.rawValue, "intensity"); engine?.setIntensity(intensity) }
    }
    var mode: MiningMode {
        didSet {
            // "Now" only lasts until the app quits.
            save((mode == .always ? .automatic : mode).rawValue, "mode")
            if mode == .off { stopEngine() }
            checkNow()
        }
    }

    private(set) var decision: Decision = .wait(.inUse)
    private(set) var connection: ConnectionState = .disconnected
    private(set) var stats = MinerStats()
    private(set) var batteryTemperature: Double?
    private(set) var loginItemEnabled = SMAppService.mainApp.status == .enabled
    private(set) var problem: String?

    private var totals = MinerStats()
    private var engine: MinerEngine?
    private var activity: NSObjectProtocol?
    private var pause: Task<Void, Never>?
    private let sensors = SensorReader()
    private let defaults = UserDefaults.standard

    var isMining: Bool { engine != nil && connection == .ready }

    var isConfigured: Bool { !cleanHost.isEmpty && UInt16(exactly: port) != nil && port > 0 && addressLooksValid }

    var addressLooksValid: Bool {
        let value = cleanAddress
        let isPlain = value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return isPlain && (26...90).contains(value.count)
            && (value.lowercased().hasPrefix("bc1") || value.hasPrefix("1") || value.hasPrefix("3"))
    }

    private var cleanHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    init() {
        host = defaults.string(forKey: "host") ?? ""
        port = defaults.object(forKey: "port") as? Int ?? 3335
        address = defaults.string(forKey: "address") ?? ""
        idleMinutes = defaults.object(forKey: "idleMinutes") as? Int ?? 5
        intensity = defaults.string(forKey: "intensity").flatMap(Intensity.init) ?? .gentle
        mode = defaults.string(forKey: "mode").flatMap(MiningMode.init) ?? .automatic
        Task { [weak self] in
            while let self {
                await evaluate()
                await waitForNextCheck()
            }
        }
    }

    func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            problem = nil
        } catch {
            problem = String(localized: "Login item: \(error.localizedDescription)")
        }
        loginItemEnabled = SMAppService.mainApp.status == .enabled
    }

    private func waitForNextCheck() async {
        let duration = engine == nil ? Self.checkWhileWaiting : Self.checkWhileMining
        let task = Task { _ = try? await Task.sleep(for: duration) }
        pause = task
        await task.value
    }

    private func checkNow() { pause?.cancel() }

    /// Sensors and GPU setup take up to 160 ms. They run in the background so
    /// the interface reacts to every click at once.
    private func evaluate() async {
        let state = await sensors.read()
        if batteryTemperature != state.batteryTemperature { batteryTemperature = state.batteryTemperature }
        let new = decide(mode, state, idleMinutes: idleMinutes, wasMining: engine != nil)
        if new != decision { decision = new }
        if new == .mine, isConfigured { await startEngine() } else { stopEngine() }
    }

    private func startEngine() async {
        guard engine == nil, let port = UInt16(exactly: port) else { return }
        let pool = PoolSettings(host: cleanHost, port: port, address: cleanAddress, worker: "macbook")
        let requestedMode = mode
        do {
            let new = try await sensors.makeEngine(pool, intensity)
            // If the settings changed in the meantime, the next check decides again.
            guard mode == requestedMode, pool.host == cleanHost, pool.address == cleanAddress,
                  Int(pool.port) == self.port else { return checkNow() }
            new.setIntensity(intensity)
            new.onConnection = { [weak self, weak new] state in
                Task { @MainActor in
                    guard let self, let new, new === self.engine else { return }
                    self.connection = state
                }
            }
            new.onStats = { [weak self, weak new] stats in
                Task { @MainActor in
                    guard let self, let new, new === self.engine else { return }
                    self.show(stats)
                }
            }
            engine = new
            problem = nil
            // Keeps the Mac awake while mining. The display may turn off.
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled], reason: "Mining Bitcoin while idle")
            new.start()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func stopEngine() {
        guard let engine else { return }
        engine.stop()
        self.engine = nil
        totals = stats
        stats.hashRate = 0
        connection = .disconnected
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func restart() {
        stopEngine()
    }

    /// Adds up all mining sessions since the app started.
    private func show(_ current: MinerStats) {
        var sum = current
        sum.accepted += totals.accepted
        sum.rejected += totals.rejected
        sum.blocks += totals.blocks
        sum.bestDifficulty = max(sum.bestDifficulty, totals.bestDifficulty)
        stats = sum
    }

    private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: key) }
}

/// Everything that may take time, away from the interface.
private actor SensorReader {
    private let monitor = SystemMonitor()

    func read() -> SystemState { monitor.read() }

    func makeEngine(_ pool: PoolSettings, _ intensity: Intensity) throws -> MinerEngine {
        try MinerEngine(pool: pool, intensity: intensity)
    }
}
