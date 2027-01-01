import Foundation

/// Measures hash rate and heat without a pool, under the same load as mining:
/// the GPU at the chosen level plus all efficiency cores. Stops at the
/// protection limits.
public func benchmark(_ intensity: Intensity, seconds: Double, _ monitor: SystemMonitor) throws {
    let pool = PoolSettings(host: "", port: 0, address: "", worker: "")
    let engine = try MinerEngine(pool: pool, intensity: intensity)
    let lock = NSLock()
    var rate = 0.0
    engine.onStats = { stats in lock.withLock { rate = stats.hashRate } }
    engine.startOffline()
    defer { engine.stop() }
    let begin = Date()
    while Date().timeIntervalSince(begin) < seconds {
        Thread.sleep(forTimeInterval: min(15, seconds))
        let state = monitor.read()
        print(String(format: "%4.0f s  %6.1f MH/s  battery %.1f °C  chip %.1f °C  thermal pressure %@",
                     Date().timeIntervalSince(begin), lock.withLock { rate } / 1e6, state.batteryTemperature ?? -1,
                     monitor.chipTemperature ?? -1, state.thermalPressure ? "yes" : "no"))
        if state.thermalPressure || (state.batteryTemperature ?? 99) >= Protection.stopTemperature {
            print("Protection limit reached, stopping.")
            return
        }
    }
}
