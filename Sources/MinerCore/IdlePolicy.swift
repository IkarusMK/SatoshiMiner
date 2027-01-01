import Foundation

public enum MiningMode: String, CaseIterable, Sendable { case automatic, always, off }

public struct SystemState: Equatable, Sendable {
    public var idleSeconds: TimeInterval
    public var onPower: Bool
    public var thermalPressure: Bool
    public var displayHeldAwake: Bool
    public var lowPowerMode: Bool
    public var batteryTemperature: Double?
    public var batteryLevel: Int?
}

public enum WaitReason: Equatable, Sendable {
    case off, battery, charging, hot, lowPower, unknown, inUse, video
}

public enum Decision: Equatable, Sendable {
    case mine
    case wait(WaitReason)
}

/// Limits that protect the battery. Deliberately not a setting.
public enum Protection {
    /// Mining pauses from here ...
    public static let stopTemperature = 35.0
    /// ... and only starts again from here down.
    public static let resumeTemperature = 32.0
    /// Charging and hashing at once heats twice, so charging comes first.
    public static let minimumBatteryLevel = 80
}

public func decide(_ mode: MiningMode, _ state: SystemState, idleMinutes: Int, wasMining: Bool) -> Decision {
    if mode == .off { return .wait(.off) }

    // Protecting the hardware: applies in every mode.
    if !state.onPower { return .wait(.battery) }
    if state.lowPowerMode { return .wait(.lowPower) }
    if state.thermalPressure { return .wait(.hot) }
    guard let temperature = state.batteryTemperature, let level = state.batteryLevel else { return .wait(.unknown) }
    let isTooWarm = wasMining ? temperature >= Protection.stopTemperature : temperature > Protection.resumeTemperature
    if isTooWarm { return .wait(.hot) }
    if level < Protection.minimumBatteryLevel { return .wait(.charging) }

    if mode == .always { return .mine }
    if state.idleSeconds < Double(idleMinutes) * 60 { return .wait(.inUse) }
    if state.displayHeldAwake { return .wait(.video) }
    return .mine
}
