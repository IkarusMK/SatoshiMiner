import XCTest
@testable import MinerCore

final class IdlePolicyTests: XCTestCase {
    private func state(idle: TimeInterval = 600, power: Bool = true, thermal: Bool = false,
                       display: Bool = false, lowPower: Bool = false,
                       temperature: Double? = 29, level: Int? = 100) -> SystemState {
        SystemState(idleSeconds: idle, onPower: power, thermalPressure: thermal,
                    displayHeldAwake: display, lowPowerMode: lowPower,
                    batteryTemperature: temperature, batteryLevel: level)
    }
    private func check(_ mode: MiningMode, _ state: SystemState, wasMining: Bool = false) -> Decision {
        decide(mode, state, idleMinutes: 5, wasMining: wasMining)
    }

    func testMinesWhenIdleOnPower() {
        XCTAssertEqual(check(.automatic, state()), .mine)
    }
    func testWaitsWhileInUse() {
        XCTAssertEqual(check(.automatic, state(idle: 299)), .wait(.inUse))
        XCTAssertEqual(check(.automatic, state(idle: 300)), .mine)
    }
    func testStopsAtOnceWhenUserReturns() {
        XCTAssertEqual(check(.automatic, state(idle: 0), wasMining: true), .wait(.inUse))
    }
    func testWaitsDuringVideo() {
        XCTAssertEqual(check(.automatic, state(display: true)), .wait(.video))
    }
    func testManualIgnoresUseButNotOff() {
        XCTAssertEqual(check(.always, state(idle: 0, display: true)), .mine)
        XCTAssertEqual(check(.off, state()), .wait(.off))
    }

    // Protecting the hardware applies in EVERY mode, "Now" included.
    func testProtectionAppliesInEveryMode() {
        for mode in [MiningMode.automatic, .always] {
            XCTAssertEqual(check(mode, state(power: false)), .wait(.battery))
            XCTAssertEqual(check(mode, state(lowPower: true)), .wait(.lowPower))
            XCTAssertEqual(check(mode, state(thermal: true), wasMining: true), .wait(.hot))
            XCTAssertEqual(check(mode, state(temperature: 35), wasMining: true), .wait(.hot))
            XCTAssertEqual(check(mode, state(level: 79)), .wait(.charging))
        }
    }
    /// Resumes only from 32 degrees down, otherwise it would flap at the limit.
    func testResumesOnlyAfterCoolingDown() {
        XCTAssertEqual(check(.automatic, state(temperature: 34), wasMining: true), .mine)
        XCTAssertEqual(check(.automatic, state(temperature: 34), wasMining: false), .wait(.hot))
        XCTAssertEqual(check(.automatic, state(temperature: 32), wasMining: false), .mine)
    }
    /// If the battery cannot be read, do not mine.
    func testUnknownBatteryMeansNoMining() {
        XCTAssertEqual(check(.always, state(temperature: nil)), .wait(.unknown))
        XCTAssertEqual(check(.always, state(level: nil)), .wait(.unknown))
    }

    /// "Now" ends by itself, so nobody mines on by accident.
    func testNowEndsAfterAnHour() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(modeNow(.always, startedAt: start, now: start.addingTimeInterval(3599)), .always)
        XCTAssertEqual(modeNow(.always, startedAt: start, now: start.addingTimeInterval(3600)), .automatic)
        XCTAssertEqual(modeNow(.always, startedAt: start, now: start.addingTimeInterval(-60)), .automatic)
        XCTAssertEqual(modeNow(.off, startedAt: start, now: start.addingTimeInterval(9999)), .off)
        XCTAssertEqual(modeNow(.automatic, startedAt: start, now: start.addingTimeInterval(9999)), .automatic)
    }
}
