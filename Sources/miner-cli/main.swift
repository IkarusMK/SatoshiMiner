// Tool for measuring and testing, independent of the app.
//   miner-cli sensors
//   miner-cli bench <gentle|balanced|full> <seconds>
//   miner-cli mine <host> <port> <address> <seconds> [difficulty] [level] [pool key]
import Foundation
import MinerCore

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
let monitor = SystemMonitor()

func text(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "?" }

switch arguments.first {
case "sensors":
    print(monitor.read(), "Chip:", text(monitor.chipTemperature))
case "bench" where arguments.count == 3:
    try benchmark(Intensity(rawValue: arguments[1]) ?? .gentle, seconds: Double(arguments[2]) ?? 30, monitor)
case "mine" where arguments.count >= 5:
    let pool = PoolSettings(host: arguments[1], port: UInt16(arguments[2]) ?? 3335,
                            address: arguments[3], worker: "cli",
                            key: arguments.count > 7 ? PoolKey(arguments[7]) : nil)
    guard arguments.count <= 7 || pool.key != nil else { fatalError("This is not a pool key.") }
    let engine = try MinerEngine(pool: pool, intensity: arguments.count > 6 ? Intensity(rawValue: arguments[6]) ?? .gentle : .gentle,
                                 difficulty: arguments.count > 5 ? Double(arguments[5]) : nil)
    let closed = DispatchSemaphore(value: 0)
    engine.onConnection = {
        print("Connection:", $0)
        if $0 == .disconnected { closed.signal() }
    }
    var last = MinerStats()
    engine.onStats = { stats in
        if stats.accepted != last.accepted || stats.rejected != last.rejected { print(stats) }
        last = stats
    }
    engine.start()
    Thread.sleep(forTimeInterval: Double(arguments[4]) ?? 30)
    engine.stop()
    _ = closed.wait(timeout: .now() + 70)
    print("END", last)
default:
    print("miner-cli sensors | bench <level> <seconds> | mine <host> <port> <address> <seconds> [difficulty] [level] [pool key]")
}
