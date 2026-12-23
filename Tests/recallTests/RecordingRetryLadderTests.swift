import XCTest
@testable import recall

@MainActor
final class RecordingRetryLadderTests: XCTestCase {
    private func instantLadder() -> RecordingRetryLadder { RecordingRetryLadder(sleep: { _ in }) }

    func testWaitsGrowToThirtyMinutesAndStayThere() async {
        let ladder = instantLadder()
        var waits: [Int] = []
        for _ in 0..<9 {
            waits.append(await ladder.waitForNextAttempt())
            ladder.noteFailure(refused: false)
        }
        XCTAssertEqual(waits, [10, 30, 60, 120, 300, 900, 1800, 1800, 1800])
    }

    func testARefusalWaitsLongerThanAnOrdinaryFailure() async {
        let ladder = instantLadder()
        var waits: [Int] = []
        for _ in 0..<5 {
            waits.append(await ladder.waitForNextAttempt())
            ladder.noteFailure(refused: true)
        }
        XCTAssertEqual(waits, [10, 60, 120, 300, 900])
        XCTAssertEqual(ladder.refusals, 5)
        ladder.noteFailure(refused: false)
        XCTAssertEqual(ladder.refusals, 0, "another kind of failure leaves the refusal waits")
    }

    /// The gap this closes: recording that had stopped in the background stayed off for up to
    /// 30 minutes after the owner opened the app, because opening it did not reach the wait.
    func testOpeningTheAppEndsTheWaitAndStartsTheLadderOver() async {
        let ladder = RecordingRetryLadder(sleep: { seconds in
            // The first two waits pass at once; the third would outlast the test.
            if seconds > 60 { try? await Task.sleep(for: .seconds(3600)) }
        })
        for _ in 0..<2 {
            _ = await ladder.waitForNextAttempt()
            ladder.noteFailure(refused: true)
        }
        let opened = Date()
        let attempt = Task { await ladder.waitForNextAttempt() }
        try? await Task.sleep(for: .milliseconds(30))
        ladder.appOpened()
        _ = await attempt.value
        XCTAssertLessThan(Date().timeIntervalSince(opened), 5)
        XCTAssertEqual(ladder.refusals, 0)

        ladder.noteFailure(refused: false)
        let next = await ladder.waitForNextAttempt()
        XCTAssertEqual(next, 10, "the short waits come first again")
    }

    func testOpeningTheAppDuringAnAttemptIsNotLost() async {
        let ladder = instantLadder()
        _ = await ladder.waitForNextAttempt()
        // The attempt is running when the app comes to the front, and then fails.
        ladder.appOpened()
        ladder.noteFailure(refused: true)
        let immediate = await ladder.waitForNextAttempt()
        XCTAssertEqual(immediate, 0)
        ladder.noteFailure(refused: false)
        let after = await ladder.waitForNextAttempt()
        XCTAssertEqual(after, 10, "only one wait is skipped")
    }

    func testAnOwnerStopEndsTheWait() async {
        let ladder = RecordingRetryLadder(sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        let started = Date()
        let loop = Task { await ladder.waitForNextAttempt() }
        try? await Task.sleep(for: .milliseconds(30))
        loop.cancel()
        _ = await loop.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}
