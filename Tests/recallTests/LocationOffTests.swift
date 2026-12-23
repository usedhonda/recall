import CoreLocation
import XCTest
@testable import recall

@MainActor
final class LocationOffTests: XCTestCase {
    private static let key = "telemetryLocationEnabled"
    private var saved: Any?

    override func setUp() async throws { saved = UserDefaults.standard.object(forKey: Self.key) }
    override func tearDown() async throws { UserDefaults.standard.set(saved, forKey: Self.key) }

    /// Audio uploads and glasses photos attach `currentLocation`. It used to survive the switch,
    /// so both went on carrying the last position until the process ended.
    func testSwitchingOffForgetsThePositionAndIgnoresALateFix() async throws {
        // Negative accuracy: noted, then filtered, so the test sends nothing.
        let fix = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 1, longitude: 2), altitude: 0,
                             horizontalAccuracy: -1, verticalAccuracy: -1, timestamp: Date())
        let manager = LocationManager()
        func deliver() async throws {
            manager.locationManager(CLLocationManager(), didUpdateLocations: [fix])
            try await Task.sleep(for: .milliseconds(50))
        }

        // After a background relaunch a fix can arrive before the saved settings are restored.
        AppSettings.shared.locationEnabled = true
        XCTAssertFalse(manager.isEnabled)
        try await deliver()
        XCTAssertNotNil(manager.currentLocation)

        manager.isEnabled = false
        XCTAssertNil(manager.currentLocation)
        try await deliver()
        XCTAssertNil(manager.currentLocation, "a fix already on its way must not bring it back")
    }
}
