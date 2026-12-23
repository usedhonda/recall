import XCTest
@testable import recall

/// In the background iOS refuses every activation the app forces on its own, so these rules
/// decide whether a muted input or an interruption costs seconds or the rest of the day.
final class AudioRecoveryPolicyTests: XCTestCase {

    // MARK: - Muted input

    func testMutedInputInTheBackgroundIsHeldHoweverLongItLasts() {
        for cycles in [3, 4, 360, 100_000] {
            XCTAssertEqual(AudioRecoveryPolicy.mutedInput(silentCycles: cycles, appActive: false), .hold)
        }
    }

    func testMutedInputInTheForegroundStillRestartsTheEngine() {
        XCTAssertEqual(AudioRecoveryPolicy.mutedInput(silentCycles: 3, appActive: true), .restart)
    }

    func testAShortSilenceIsNotAMutedInput() {
        for appActive in [true, false] {
            XCTAssertEqual(AudioRecoveryPolicy.mutedInput(silentCycles: 2, appActive: appActive), .none)
        }
    }

    // MARK: - Paused engine

    func testAnOpenInterruptionInTheBackgroundIsLeftToIOS() {
        for blocked in [true, false] {
            XCTAssertEqual(
                AudioRecoveryPolicy.paused(interruptionOpen: true, appActive: false, activationBlocked: blocked),
                .waitForInterruptionEnd)
        }
    }

    func testAnOpenInterruptionInTheForegroundMayBeForced() {
        XCTAssertEqual(
            AudioRecoveryPolicy.paused(interruptionOpen: true, appActive: true, activationBlocked: false), .forceResume)
        XCTAssertEqual(
            AudioRecoveryPolicy.paused(interruptionOpen: true, appActive: true, activationBlocked: true), .retryBlocked)
    }

    func testAPauseWithNoOpenInterruptionKeepsItsOldRecovery() {
        for appActive in [true, false] {
            XCTAssertEqual(
                AudioRecoveryPolicy.paused(interruptionOpen: false, appActive: appActive, activationBlocked: false),
                .forceResume)
            XCTAssertEqual(
                AudioRecoveryPolicy.paused(interruptionOpen: false, appActive: appActive, activationBlocked: true),
                .retryBlocked)
        }
    }

    func testAnInterruptionIsOverdueOnlyAfterTheLimit() {
        let began = Date(timeIntervalSince1970: 1_000_000)
        let limit = AudioRecoveryPolicy.interruptionOverdueAfter
        XCTAssertFalse(AudioRecoveryPolicy.isInterruptionOverdue(since: nil, now: began))
        XCTAssertFalse(AudioRecoveryPolicy.isInterruptionOverdue(since: began, now: began.addingTimeInterval(limit - 1)))
        XCTAssertTrue(AudioRecoveryPolicy.isInterruptionOverdue(since: began, now: began.addingTimeInterval(limit)))
    }

    // MARK: - Foreground

    func testOpeningTheAppSettlesWhateverTheBackgroundLeftAlone() {
        XCTAssertEqual(
            AudioRecoveryPolicy.foreground(
                paused: false, activationBlocked: false, interruptionOpen: false, inputMuted: true), .restartMuted)
        XCTAssertEqual(
            AudioRecoveryPolicy.foreground(
                paused: true, activationBlocked: false, interruptionOpen: true, inputMuted: false), .resumeInterrupted)
        XCTAssertEqual(
            AudioRecoveryPolicy.foreground(
                paused: true, activationBlocked: true, interruptionOpen: true, inputMuted: false), .retryBlocked)
    }

    func testOpeningTheAppLeavesAHealthyEngineAlone() {
        XCTAssertEqual(
            AudioRecoveryPolicy.foreground(
                paused: false, activationBlocked: false, interruptionOpen: false, inputMuted: false), .none)
    }
}
