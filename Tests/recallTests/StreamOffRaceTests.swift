import CoreLocation
import XCTest
@testable import recall

@MainActor
final class StreamOffRaceTests: XCTestCase {
    private let fix = CLLocation(latitude: 1, longitude: 2)
    private var saved: [String: Any?] = [:]

    override func setUp() async throws {
        for key in ["telemetryLocationEnabled", "telemetryHealthEnabled"] {
            saved.updateValue(UserDefaults.standard.object(forKey: key), forKey: key)
        }
    }

    override func tearDown() async throws {
        for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
    }

    func testFixRechecksLocationAfterRawAppend() async {
        for stop in [true, false] {
            let manager = LocationManager()
            AppSettings.shared.locationEnabled = true
            var events: [String] = []
            await manager.handleLocationUpdate(fix, append: { _ in
                events.append("append")
                if stop { manager.isEnabled = false }
            }, send: { _ in
                events.append("send")
                return .sent(status: 200, received: 1, healthReceived: nil, body: nil)
            })
            XCTAssertEqual(events, stop ? ["append"] : ["append", "send"])
            XCTAssertEqual(manager.totalAttemptedSends, stop ? 0 : 1)
        }
    }

    func testOffAfterSchedulingHeartbeatPreventsBothSendPaths() async {
        for foreground in [true, false] {
            for stop in [true, false] {
                let manager = LocationManager()
                AppSettings.shared.locationEnabled = true
                var calls = 0
                let task = manager.scheduleHeartbeat(for: fix, isInForeground: foreground) { _ in
                    calls += 1
                    return .sent(status: 200, received: 1, healthReceived: nil, body: nil)
                }
                // The task cannot enter the main actor until this test yields.
                if stop { manager.isEnabled = false }
                await task.value
                XCTAssertEqual(calls, stop ? 0 : 1, "foreground=\(foreground)")
                XCTAssertEqual(manager.totalAttemptedSends, calls)
            }
        }
    }

    func testHealthRechecksAfterRawSyncAndAggregation() async {
        let original = TelemetryUploader.shared.healthAcknowledgmentHandler
        defer { TelemetryUploader.shared.healthAcknowledgmentHandler = original }
        for stopAt in ["sync", "aggregate", "never"] {
            let manager = HealthKitManager()
            AppSettings.shared.healthEnabled = true
            manager.restoreSettings()
            XCTAssertTrue(manager.isEnabled)
            var events: [String] = []
            await manager.readAndSend(sync: {
                events.append("sync")
                if stopAt == "sync" { manager.isEnabled = false }
            }, aggregate: {
                events.append("aggregate")
                if stopAt == "aggregate" { manager.isEnabled = false }
                return HealthPayload(collectedAt: Date(), records: [], sleep: nil, workouts: nil)
            }, send: { _ in events.append("send") })
            switch stopAt {
            case "sync": XCTAssertEqual(events, ["sync"])
            case "aggregate":
                XCTAssertEqual(events, ["sync", "aggregate"])
                if case .sending = manager.lastSendResult { XCTFail("OFF left a send pending") }
            default: XCTAssertEqual(events, ["sync", "aggregate", "send"])
            }
        }
    }
}
