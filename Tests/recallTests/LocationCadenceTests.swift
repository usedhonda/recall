import XCTest
@testable import recall

/// Cadence policy: GPS speed owns the fast tier, motion owns walking vs parked.
final class LocationCadenceTests: XCTestCase {
    func testDepartureWindowIsFiniteAndOnlyAcceptsNewFixes() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var window = LocationDepartureWindow()
        XCTAssertFalse(window.isActive(at: start))
        XCTAssertTrue(window.start(at: start))
        XCTAssertFalse(window.start(at: start.addingTimeInterval(30)))
        XCTAssertEqual(window.startedAt, start)
        XCTAssertFalse(window.acceptsNewFix(at: start, now: start.addingTimeInterval(1)))
        XCTAssertTrue(window.acceptsNewFix(at: start.addingTimeInterval(1), now: start.addingTimeInterval(2)))
        window.noteSent(fixAt: start.addingTimeInterval(1), now: start.addingTimeInterval(2))
        XCTAssertFalse(window.acceptsNewFix(at: start.addingTimeInterval(1), now: start.addingTimeInterval(3)))
        XCTAssertTrue(window.acceptsNewFix(at: start.addingTimeInterval(2), now: start.addingTimeInterval(3)))
        XCTAssertFalse(window.acceptsNewFix(at: start.addingTimeInterval(4), now: start.addingTimeInterval(3)))
        XCTAssertTrue(window.isActive(at: start.addingTimeInterval(179)))
        XCTAssertFalse(window.isActive(at: start.addingTimeInterval(180)))
        XCTAssertFalse(window.isActive(at: start.addingTimeInterval(-1)))
        XCTAssertEqual(LocationDepartureWindow.sendInterval, 10)
        window.cancel()
        XCTAssertNil(window.startedAt)
        XCTAssertNil(window.lastSentFixAt)
    }

    func testDepartureReservationBlocksASecondFirstSendAndPacesRetries() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var window = LocationDepartureWindow()
        window.start(at: start)
        let at = { (seconds: Double) in start.addingTimeInterval(seconds) }
        XCTAssertTrue(window.reserve(fixAt: at(1), now: at(2), fallback: false))
        // A second delivery while the first send is in flight is not another "first".
        XCTAssertFalse(window.reserve(fixAt: at(2), now: at(2), fallback: true))
        // The send never landed: the immediate attempt is spent and the retry waits.
        window.release(fixAt: at(1), now: at(3))
        XCTAssertNil(window.lastSentFixAt)
        XCTAssertFalse(window.reserve(fixAt: at(4), now: at(4), fallback: false))
        XCTAssertFalse(window.reserve(fixAt: at(5), now: at(5), fallback: true))
        XCTAssertTrue(window.reserve(fixAt: at(13), now: at(13), fallback: true))
        window.noteSent(fixAt: at(13), now: at(14))
        XCTAssertNil(window.reservedFixAt)
        XCTAssertNil(window.retryNotBefore)
        XCTAssertEqual(window.lastSentFixAt, at(13))
        // After a landed send, later fixes follow the ordinary rule.
        XCTAssertFalse(window.reserve(fixAt: at(15), now: at(15), fallback: false))
        XCTAssertTrue(window.reserve(fixAt: at(15), now: at(15), fallback: true))
    }

    /// Sends of an earlier fix finish late; they must not touch the one now in flight.
    func testAnotherFixsResultLeavesTheReservationAndTheNewestSentFixAlone() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var window = LocationDepartureWindow()
        window.start(at: start)
        let at = { (seconds: Double) in start.addingTimeInterval(seconds) }
        XCTAssertTrue(window.reserve(fixAt: at(5), now: at(5), fallback: false))
        window.release(fixAt: at(3), now: at(6))
        XCTAssertEqual(window.reservedFixAt, at(5))
        XCTAssertNil(window.retryNotBefore)
        window.noteSent(fixAt: at(5), now: at(7))
        window.noteSent(fixAt: at(3), now: at(8))
        XCTAssertEqual(window.lastSentFixAt, at(5), "an older fix landing late does not move it back")
    }

    func testWiFiObservationsCannotCrossConnectionGenerations() {
        var connection = WiFiConnectionGeneration()
        let beforeJoin = connection.generation
        connection.update(isConnected: true)
        let first = connection.generation
        XCTAssertFalse(connection.observe(ssid: "fixture-home", generation: beforeJoin))
        XCTAssertTrue(connection.observe(ssid: "fixture-home", generation: first))
        connection.update(isConnected: true)
        XCTAssertEqual(connection.generation, first)
        XCTAssertEqual(connection.ssid, "fixture-home")
        connection.update(isConnected: false)
        XCTAssertNil(connection.ssid)
        XCTAssertFalse(connection.observe(ssid: "fixture-home", generation: first))
        connection.update(isConnected: true)
        XCTAssertFalse(connection.observe(ssid: "fixture-home", generation: first))
        XCTAssertFalse(connection.observe(ssid: "", generation: connection.generation))
        XCTAssertTrue(connection.observe(ssid: "fixture-work", generation: connection.generation))
    }

    func testFastSpeedEntersFastTierEvenWhenMotionSaysStill() {
        // A train or a smooth car can read as stationary to the motion chip.
        let tier = LocationCadencePolicy.tier(
            speed: 60,
            motionSaysMoving: false,
            secondsSinceLastMovement: 3600
        )
        XCTAssertEqual(tier, .fast)
        XCTAssertEqual(LocationCadencePolicy.sendInterval(for: tier), 30)
    }

    func testMotionWalkingKeepsWalkingTierWithoutSpeed() {
        let tier = LocationCadencePolicy.tier(
            speed: nil,
            motionSaysMoving: true,
            secondsSinceLastMovement: 3600
        )
        XCTAssertEqual(tier, .walking)
    }

    func testParkedOnlyAfterGraceWithNoSpeedAndNoMotion() {
        let stillInGrace = LocationCadencePolicy.tier(
            speed: 0.1,
            motionSaysMoving: false,
            secondsSinceLastMovement: 60
        )
        XCTAssertEqual(stillInGrace, .walking)

        let parked = LocationCadencePolicy.tier(
            speed: 0.1,
            motionSaysMoving: false,
            secondsSinceLastMovement: 300
        )
        XCTAssertEqual(parked, .parked)
        XCTAssertEqual(LocationCadencePolicy.sendInterval(for: parked), 300)
    }

    func testCoarseFixSpeedIsNotTrusted() {
        // The first fix after GPS resumes can claim a wild speed while the phone is still.
        XCTAssertNil(LocationCadencePolicy.trustedSpeed(fixSpeed: 23.3, horizontalAccuracy: 1414))
        XCTAssertEqual(LocationCadencePolicy.trustedSpeed(fixSpeed: 23.3, horizontalAccuracy: 12), 23.3)
        XCTAssertNil(LocationCadencePolicy.trustedSpeed(fixSpeed: -1, horizontalAccuracy: 12))
    }

    func testSlowWalkSpeedCountsAsMovingWithoutMotionPermission() {
        let tier = LocationCadencePolicy.tier(
            speed: 1.2,
            motionSaysMoving: false,
            secondsSinceLastMovement: 3600
        )
        XCTAssertEqual(tier, .walking)
    }

    func testStarvationWatchdogWaitsTwoHeartbeatsWhileParkedAndIdle() {
        let restart = { (cadence: LocationCadence, probing: Bool, departure: Bool, kick: Bool, silent: Double) in
            LocationCadencePolicy.shouldRestartStarvedUpdates(
                cadence: cadence, probing: probing, departureActive: departure, kickActive: kick,
                secondsSinceLastFix: silent, starvedAfter: 180)
        }
        XCTAssertFalse(restart(.parked, false, false, false, 300))
        XCTAssertTrue(restart(.parked, false, false, false, 601))
        XCTAssertTrue(restart(.parked, true, false, false, 181))
        XCTAssertTrue(restart(.parked, false, true, false, 181))
        XCTAssertTrue(restart(.parked, false, false, true, 181))
        XCTAssertFalse(restart(.walking, false, false, false, 179))
        XCTAssertTrue(restart(.walking, false, false, false, 181))
        XCTAssertTrue(restart(.fast, false, false, false, 181))
    }

    func testProbeFixSuppressesUnmovedFixesAndClosesOnlyOnFreshOnes() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let decide = { (fixAt: Date, prev: Double?, sent: Double?) in
            LocationCadencePolicy.probeFixDecision(
                fixAt: fixAt, probeStartedAt: start,
                distanceFromPreviousGood: prev, distanceFromLastSent: sent, threshold: 20)
        }
        let fresh = start.addingTimeInterval(5)
        let cached = start.addingTimeInterval(-5)
        // Fresh and unmoved: not sent, probe closes.
        XCTAssertTrue(decide(fresh, 8, 12) == (true, true))
        // Cached but unmoved: not sent, probe stays open.
        XCTAssertTrue(decide(cached, 1, 1) == (true, false))
        // Moved (either reference) or nothing sent yet: sent as usual, probe stays open.
        XCTAssertTrue(decide(fresh, 8, 45) == (false, false))
        XCTAssertTrue(decide(fresh, 45, 8) == (false, false))
        XCTAssertTrue(decide(fresh, nil, 1) == (false, false))
        XCTAssertTrue(decide(fresh, 1, nil) == (false, false))
    }

    /// The documented limits themselves, where a changed comparison would show first.
    func testEveryLimitBelongsToTheSideItsDocumentationNames() {
        XCTAssertEqual(LocationCadencePolicy.trustedSpeed(fixSpeed: 0, horizontalAccuracy: 0), 0)
        XCTAssertEqual(LocationCadencePolicy.trustedSpeed(fixSpeed: 3, horizontalAccuracy: 50), 3)
        XCTAssertNil(LocationCadencePolicy.trustedSpeed(fixSpeed: 3, horizontalAccuracy: 50.1))

        func tier(_ speed: Double?, quietFor seconds: TimeInterval) -> LocationCadence {
            LocationCadencePolicy.tier(speed: speed, motionSaysMoving: false, secondsSinceLastMovement: seconds)
        }
        XCTAssertEqual(tier(5, quietFor: 999), .fast)
        XCTAssertEqual(tier(0.7, quietFor: 999), .walking)
        XCTAssertEqual(tier(nil, quietFor: 119), .walking)
        XCTAssertEqual(tier(nil, quietFor: 120), .parked)

        XCTAssertTrue(LocationCadencePolicy.shouldRestartStarvedUpdates(
            cadence: .walking, probing: false, departureActive: false, kickActive: false,
            secondsSinceLastFix: 90, starvedAfter: 90))

        let opened = Date(timeIntervalSince1970: 1_800_000_000)
        func decide(_ previous: Double, _ sent: Double) -> (suppressSend: Bool, closeProbe: Bool) {
            LocationCadencePolicy.probeFixDecision(fixAt: opened, probeStartedAt: opened,
                distanceFromPreviousGood: previous, distanceFromLastSent: sent, threshold: 20)
        }
        XCTAssertTrue(decide(19, 19) == (true, true), "a fix taken as the probe opens closes it")
        XCTAssertTrue(decide(20, 1) == (false, false))
        XCTAssertTrue(decide(1, 20) == (false, false))
    }

    func testANewDepartureStartsWithoutTheLastOnesHistory() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var window = LocationDepartureWindow()
        window.start(at: start)
        XCTAssertTrue(window.isActive(at: start))
        window.noteSent(fixAt: start.addingTimeInterval(1), now: start.addingTimeInterval(2))
        let next = start.addingTimeInterval(600)
        XCTAssertTrue(window.start(at: next))
        XCTAssertNil(window.lastSentFixAt)
        XCTAssertFalse(window.immediateAttemptUsed)
    }
}
