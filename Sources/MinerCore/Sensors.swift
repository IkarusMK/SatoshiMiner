import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

/// Reads the temperature sensors. On macOS 27 the battery temperature is no
/// longer in the battery's IORegistry entry, only in the HID sensors. Apple
/// does not document this interface; if it goes away, this returns nil and
/// the app does not mine.
public final class TemperatureSensors {
    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatching = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (AnyObject, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEvent = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias FloatValue = @convention(c) (AnyObject, Int32) -> Double

    private static let temperatureEvent: Int64 = 15
    private static let plausible = 1.0...130.0

    private let client: AnyObject
    private let batteryServices: [AnyObject]
    private let chipServices: [AnyObject]
    private let copyEvent: CopyEvent
    private let floatValue: FloatValue

    public init?() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let match = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let services = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let property = dlsym(handle, "IOHIDServiceClientCopyProperty"),
              let event = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let value = dlsym(handle, "IOHIDEventGetFloatValue"),
              let client = unsafeBitCast(create, to: Create.self)(nil)?.takeRetainedValue()
        else { return nil }
        self.client = client
        copyEvent = unsafeBitCast(event, to: CopyEvent.self)
        floatValue = unsafeBitCast(value, to: FloatValue.self)
        unsafeBitCast(match, to: SetMatching.self)(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let all = unsafeBitCast(services, to: CopyServices.self)(client)?.takeRetainedValue() as? [AnyObject] ?? []
        let copyProperty = unsafeBitCast(property, to: CopyProperty.self)
        func named(_ test: (String) -> Bool) -> [AnyObject] {
            all.filter { test(copyProperty($0, "Product" as CFString)?.takeRetainedValue() as? String ?? "") }
        }
        batteryServices = named { $0.contains("battery") }
        chipServices = named { $0.contains("tdie") }
    }

    /// The warmest sensor in the battery, in degrees Celsius.
    public var battery: Double? { hottest(batteryServices) }
    /// The warmest sensor in the chip.
    public var chip: Double? { hottest(chipServices) }

    private func hottest(_ services: [AnyObject]) -> Double? {
        services.compactMap { service in
            copyEvent(service, Self.temperatureEvent, 0, 0)
                .map { floatValue($0.takeRetainedValue(), Int32(Self.temperatureEvent << 16)) }
        }.filter(Self.plausible.contains).max()
    }
}

public final class SystemMonitor {
    private let sensors = TemperatureSensors()

    public init() {}

    public var chipTemperature: Double? { sensors?.chip }

    public func read() -> SystemState {
        let power = Self.powerSource()
        let process = ProcessInfo.processInfo
        return SystemState(
            idleSeconds: Self.idleSeconds,
            onPower: power.onPower,
            thermalPressure: process.thermalState != .nominal,
            displayHeldAwake: Self.displayHeldAwake,
            lowPowerMode: process.isLowPowerModeEnabled,
            batteryTemperature: sensors?.battery,
            batteryLevel: power.level)
    }

    /// Seconds since the last input (keyboard, mouse, trackpad).
    private static var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static func powerSource() -> (onPower: Bool, level: Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (false, nil) }
        let onPower = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSACPowerValue
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let level = sources.lazy.compactMap {
            IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
        }.compactMap { $0[kIOPSCurrentCapacityKey] as? Int }.first
        return (onPower, level)
    }

    /// Is an app keeping the display awake (film, video call, presentation)?
    private static var displayHeldAwake: Bool {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
              let values = status?.takeRetainedValue() as? [String: Int] else { return false }
        return (values[kIOPMAssertionTypePreventUserIdleDisplaySleep] ?? 0) > 0
    }
}
