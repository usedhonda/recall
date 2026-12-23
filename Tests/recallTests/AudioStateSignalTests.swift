import XCTest
@testable import recall

/// The server alarms on some of these states and deliberately not on others, so the
/// mapping is a contract: a user stop reported as internal would nag the owner for
/// switching recording off, and an internal stop reported as a user stop would hide
/// exactly the outage the signal exists to reveal.
final class AudioStateSignalTests: XCTestCase {
    func testTheOwnersSwitchWinsOverWhateverTheEngineIsDoing() {
        for engine in [AudioStateSignal.Engine.none, .idle, .listening, .recording, .paused] {
            XCTAssertEqual(
                AudioStateSignal.describe(toggleOn: false, engine: engine, blockReason: "cannotInterruptOthers"),
                "stopped:user"
            )
        }
    }

    func testSwitchOnButNothingRunningIsNotTheOwnersDoing() {
        XCTAssertEqual(AudioStateSignal.describe(toggleOn: true, engine: .none, blockReason: nil), "stopped:internal")
        XCTAssertEqual(AudioStateSignal.describe(toggleOn: true, engine: .idle, blockReason: nil), "stopped:internal")
    }

    func testARefusedResumeNamesItsReason() {
        XCTAssertEqual(
            AudioStateSignal.describe(toggleOn: true, engine: .paused, blockReason: "cannotInterruptOthers"),
            "blocked:cannotInterruptOthers"
        )
        XCTAssertEqual(
            AudioStateSignal.describe(toggleOn: true, engine: .paused, blockReason: "insufficientPriority"),
            "blocked:insufficientPriority"
        )
        XCTAssertEqual(
            AudioStateSignal.describe(toggleOn: true, engine: .paused, blockReason: nil),
            "blocked:interrupted"
        )
    }

    func testAMutedInputIsNotReportedAsListening() {
        for engine in [AudioStateSignal.Engine.listening, .recording] {
            let state = AudioStateSignal.describe(
                toggleOn: true, engine: engine, blockReason: nil, inputMuted: true)
            XCTAssertEqual(state, "blocked:inputMuted")
            XCTAssertEqual(AudioStateSignal.healthClass(of: state), "blocked:inputMuted")
        }
        XCTAssertEqual(
            AudioStateSignal.describe(toggleOn: false, engine: .listening, blockReason: nil, inputMuted: true),
            "stopped:user")
    }

    func testAnInterruptionThatNeverEndedGetsANameTheServerAlarmsOn() {
        XCTAssertEqual(
            AudioStateSignal.describe(
                toggleOn: true, engine: .paused, blockReason: nil, interruptionOverdue: true),
            "blocked:interruptionNotEnded")
        XCTAssertEqual(
            AudioStateSignal.describe(
                toggleOn: true, engine: .paused, blockReason: "insufficientPriority", interruptionOverdue: true),
            "blocked:insufficientPriority")
    }

    func testListeningAndRecordingAreOneHealthClass() {
        // Otherwise every sentence would send a message.
        XCTAssertEqual(AudioStateSignal.healthClass(of: "listening"), "capturing")
        XCTAssertEqual(AudioStateSignal.healthClass(of: "recording"), "capturing")
        XCTAssertEqual(AudioStateSignal.healthClass(of: "blocked:cannotInterruptOthers"), "blocked:cannotInterruptOthers")
        XCTAssertEqual(AudioStateSignal.healthClass(of: "stopped:user"), "stopped:user")
    }

    func testLiveEngineOverridesStaleRecordingFlagButNotAUserStop() {
        XCTAssertTrue(AudioStateSignal.toggleOn(isRecordingFlag: false, ownerStopped: false, engine: .listening))
        XCTAssertTrue(AudioStateSignal.toggleOn(isRecordingFlag: false, ownerStopped: false, engine: .recording))
        XCTAssertFalse(AudioStateSignal.toggleOn(isRecordingFlag: true, ownerStopped: true, engine: .listening),
                       "a stop the owner asked for always wins")
        XCTAssertFalse(AudioStateSignal.toggleOn(isRecordingFlag: false, ownerStopped: false, engine: .idle))
        XCTAssertTrue(AudioStateSignal.toggleOn(isRecordingFlag: true, ownerStopped: false, engine: .none))
    }
}
