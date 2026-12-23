import SwiftData
import UIKit
import XCTest
@testable import recall

@MainActor
final class DurableOffAndChannelAckTests: XCTestCase {
    func testStreamDefaultsPreserveExplicitOffAcrossRestoration() throws {
        let suiteName = "stream-startup-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keys = ["telemetryHealthEnabled", "telemetryLocationEnabled", "telemetryLocationBackgroundEnabled"]
        for key in keys {
            XCTAssertTrue(AppSettings.storedStreamEnabled(forKey: key, defaults: defaults), key)
            XCTAssertNil(defaults.object(forKey: key), "reading a default must not persist it")
            defaults.set(false, forKey: key)
            XCTAssertFalse(AppSettings.storedStreamEnabled(forKey: key, defaults: defaults), key)
            XCTAssertFalse(AppSettings.storedStreamEnabled(forKey: key, defaults: defaults), "restoration must preserve OFF")
            defaults.set(true, forKey: key)
            XCTAssertTrue(AppSettings.storedStreamEnabled(forKey: key, defaults: defaults), key)
        }
    }

    /// Earlier builds ignored the glasses switch at launch, so the owner saw ON over a stored
    /// OFF. The update that honors the switch must not turn the stream off by itself.
    func testAnUnheededGlassesOffIsDroppedAndTheOwnersOwnOffStays() throws {
        let suiteName = "glasses-switch-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = "glassesAutoImportEnabled"
        defaults.set(false, forKey: key)
        AppSettings.dropUnheededGlassesOff(defaults: defaults)
        XCTAssertTrue(AppSettings.storedStreamEnabled(forKey: key, defaults: defaults))

        // The top screen accepts taps before the launch gets to the drop.
        defaults.set(false, forKey: key)
        AppSettings.setGlassesAutoImport(true, defaults: defaults)
        AppSettings.setGlassesAutoImport(false, defaults: defaults)
        AppSettings.dropUnheededGlassesOff(defaults: defaults)
        XCTAssertFalse(AppSettings.storedStreamEnabled(forKey: key, defaults: defaults), "the owner's own OFF")
    }

    func testDeploymentLaunchKeepsAStoredStopThroughTheActivationCallback() {
        let key = LaunchContext.preserveOffEnvironmentKey
        func background(_ state: UIApplication.State, _ env: [String: String], stop: Bool) -> Bool {
            LaunchContext.isBackgroundLaunch(applicationState: state, environment: env, userStopIntent: stop)
        }
        XCTAssertTrue(background(.inactive, [key: "1"], stop: true), "deployment launch with a stored stop stays silent")
        XCTAssertFalse(background(.inactive, [key: "1"], stop: false), "no stop stored: nothing to preserve")
        XCTAssertFalse(background(.inactive, [:], stop: true), "a normal launch is unchanged")
        XCTAssertFalse(background(.active, [key: "0"], stop: true), "only the exact flag counts")

        // The same process later receives scene-active: the caller's decision must not run
        // normal startup (which clears the stop and starts recording).
        // Ordering: the active callback marks the user foreground BEFORE the startup task reads
        // shouldStaySilent. With the deployment flag that must still be silent (start 0).
        let savedFlag = LaunchContext.deploymentPreservesOff
        let savedForeground = LaunchContext.userDidForeground
        let savedBackground = LaunchContext.launchedInBackground
        defer {
            LaunchContext.deploymentPreservesOff = savedFlag
            LaunchContext.userDidForeground = savedForeground
            LaunchContext.launchedInBackground = savedBackground
        }
        LaunchContext.deploymentPreservesOff = true
        LaunchContext.launchedInBackground = true
        LaunchContext.userDidForeground = true            // scene-active callback ran first
        XCTAssertTrue(LaunchContext.shouldStaySilent, "task after the active callback must not start recording")
        LaunchContext.userDidForeground = false           // task ran first
        XCTAssertTrue(LaunchContext.shouldStaySilent)
        LaunchContext.deploymentPreservesOff = false
        LaunchContext.userDidForeground = true
        LaunchContext.launchedInBackground = false
        RecordingStateManager.shared.userStopIntent = false
        XCTAssertFalse(LaunchContext.shouldStaySilent, "an ordinary foreground launch is unchanged")

        XCTAssertEqual(LaunchContext.foregroundAction(deploymentPreservesOff: true, ownerStopped: false), .independentStreamsOnly)
        XCTAssertEqual(LaunchContext.foregroundAction(deploymentPreservesOff: false, ownerStopped: false), .normalStartup)

        // Opening the app is not an ON: a stored stop outlives the foreground.
        XCTAssertEqual(LaunchContext.foregroundAction(deploymentPreservesOff: false, ownerStopped: true), .independentStreamsOnly)
        let state = RecordingStateManager.shared
        let savedStop = state.userStopIntent
        defer { state.userStopIntent = savedStop }
        state.userStopIntent = true
        XCTAssertTrue(LaunchContext.shouldStaySilent, "a foreground launch must not start over the owner's stop")
    }

    func testAnOffReachesTheDurableStopAndTheIdlePendingStartBeforeAnExplicitOnResumes() async {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }

        let model = RecordingViewModel()
        state.userStopIntent = false
        state.isRecording = true
        let engine = AudioRecordingEngine()
        model.engine = engine
        let engineStart = engine.startGenerationToken
        let pendingStart = model.recordingOperationGeneration.token
        XCTAssertTrue(model.acceptsRecordingOperation(pendingStart), "a start waiting in back-off is accepted before the OFF")

        // The Control Center caller: the stop is durable before any observer runs.
        state.applyExternalToggle(false)
        XCTAssertTrue(state.userStopIntent, "OFF saves the stop even if the app process never runs")
        XCTAssertFalse(state.isRecording)

        // The app handles the toggle while the engine is idle (nothing "active"), but the silent
        // player that recovery relies on is still running.
        BackgroundKeepAlive.shared.start()
        await model.handleExternalToggle()
        XCTAssertFalse(BackgroundKeepAlive.shared.isPlaying)
        XCTAssertFalse(model.acceptsRecordingOperation(pendingStart),
                       "the pending start must not resume capture after the OFF")

        XCTAssertNotEqual(engine.startGenerationToken, engineStart,
                          "a first Engine.start() still suspended must also be invalidated, not only the VM operation")

        // A later explicit ON is not refused by the stop that was kept.
        state.applyExternalToggle(true)
        XCTAssertTrue(state.isRecording)
        XCTAssertFalse(state.userStopIntent, "an ON saved while the app is not running must survive until it launches")
        model.recordingOperationGeneration.invalidate()
        XCTAssertTrue(model.acceptsRecordingOperation(model.recordingOperationGeneration.token))
    }

    func testAStartFinishingAfterAnOffDoesNotHideThatOff() {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }

        state.applyExternalToggle(true)
        XCTAssertTrue(state.wantsRecording)
        state.applyExternalToggle(false)
        // What Control Center shows is no command, whoever wrote it last.
        state.isRecording = true
        XCTAssertFalse(state.wantsRecording)
    }

    /// Control Center writes two values. A notification handled between them read the new ON as
    /// an OFF and stored that OFF over it.
    func testAnOnFromControlCenterSurvivesANotificationHandledHalfwayThroughIt() async {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }

        let model = RecordingViewModel()   // knows no container, so an ON cannot start capturing here
        state.applyExternalToggle(false)
        await model.handleExternalToggle()
        XCTAssertFalse(state.wantsRecording)

        state.userStopIntent = false       // the first of the two values
        await model.handleExternalToggle()
        XCTAssertTrue(state.wantsRecording)
    }

    /// The notification observer is there before the scene hands over the container.
    func testAnOnThatCameBeforeTheContainerIsCarriedOutOnceItIsThere() async throws {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }
        // Holds the engine start before it touches the audio session.
        var release: CheckedContinuation<Void, Never>?
        AudioFinalizationQueue.shared.enqueue { await withCheckedContinuation { release = $0 } }
        await Task.yield()

        let model = RecordingViewModel()
        state.applyExternalToggle(true)
        await model.handleExternalToggle()
        XCTAssertNil(model.engine)
        model.setModelContainer(try ModelContainer(
            for: AudioChunk.self, MediaChunk.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        for _ in 0..<50 where model.engine == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.engine)

        model.turnOff()
        release?.resume()
        await AudioFinalizationQueue.shared.wait()
    }

    /// Control Center stores its OFF before the notification arrives. A start already under way
    /// used to return over it and leave its engine capturing, without a monitor, to whoever came next.
    func testAStartThatFindsAnOffStoredCarriesItOut() async throws {
        try await runStartOverALateOff(replacedByAnotherStart: false)
    }

    /// The second start replaces the first, so the OFF it finds is its to carry out.
    func testAStartThatReplacesAnotherCarriesOutTheOffItFinds() async throws {
        try await runStartOverALateOff(replacedByAnotherStart: true)
    }

    private func runStartOverALateOff(replacedByAnotherStart: Bool) async throws {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }
        var release: CheckedContinuation<Void, Never>?
        AudioFinalizationQueue.shared.enqueue { await withCheckedContinuation { release = $0 } }
        await Task.yield()

        let model = RecordingViewModel()
        state.userStopIntent = false
        let container = try ModelContainer(
            for: AudioChunk.self, MediaChunk.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let start = Task { await model.start(modelContainer: container) }
        for _ in 0..<50 where model.engine == nil { try await Task.sleep(for: .milliseconds(10)) }
        let engine = try XCTUnwrap(model.engine)
        state.userStopIntent = true        // stored by the other process, its notification not here yet
        if replacedByAnotherStart { await model.start(modelContainer: container) }
        release?.resume()
        await start.value
        XCTAssertTrue(engine.userStopped, "the start itself carried out the OFF")
        XCTAssertEqual(engine.state, .idle)
        XCTAssertFalse(BackgroundKeepAlive.shared.isPlaying)
        await AudioFinalizationQueue.shared.wait()
    }

    /// Control Center and the app both write what is shown; the last write may be the stale one.
    func testHandlingAToggleSettlesWhatControlCenterShows() async {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }

        let model = RecordingViewModel()
        for on in [false, true] {
            state.applyExternalToggle(on)
            state.isRecording = !on
            await model.handleExternalToggle()
            XCTAssertEqual(state.isRecording, on)
        }
    }

    func testOnlyTheOwnersToggleNotifiesTheApp() async throws {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }

        var notices = 0
        let token = state.observeDarwinNotification { notices += 1 }
        defer { withExtendedLifetime(token) {} }
        state.isRecording = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(notices, 0, "the app's own report must not come back to it as a command")
        state.applyExternalToggle(false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(notices, 1)
    }

    /// Launches and the health monitor call `start` too.
    func testAStartDoesNothingOverAStoredStop() async throws {
        let state = RecordingStateManager.shared
        let savedRecording = state.isRecording
        let savedStop = state.userStopIntent
        defer { state.isRecording = savedRecording; state.userStopIntent = savedStop }

        let model = RecordingViewModel()
        state.userStopIntent = false
        model.turnOff()
        XCTAssertTrue(state.userStopIntent)
        XCTAssertFalse(state.isRecording)
        let container = try ModelContainer(for: AudioChunk.self, MediaChunk.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        await model.start(modelContainer: container)
        XCTAssertNil(model.engine)
        XCTAssertTrue(state.userStopIntent)
    }

    func testAnOlderAcknowledgementDoesNotClearANewerChannelChangeAndAFailureStaysDirty() {
        let suite = UserDefaults(suiteName: "channel-ack-test-\(UUID().uuidString)")!
        func dirty(_ current: String) -> Bool {
            ChannelAckLedger.isDirty(current: current, acked: suite.string(forKey: ChannelAckLedger.key("health")))
        }
        ChannelAckLedger.record([("health", "active")], in: suite)
        XCTAssertFalse(dirty("active"))
        XCTAssertFalse(ChannelAckLedger.isDirty(current: "gated_by_user", acked: nil),
                       "never acknowledged: not an edge, the tick's first-run rule keeps it pending until ACK")

        // Health goes off; the send of that snapshot fails: nothing is recorded.
        XCTAssertTrue(dirty("gated_by_user"))
        XCTAssertTrue(dirty("gated_by_user"), "after the failed send the next tick still sees the edge")

        // A retained OLDER payload (health=active) is acknowledged while health is now off.
        ChannelAckLedger.record([("health", "active")], in: suite)
        XCTAssertTrue(dirty("gated_by_user"), "the old acknowledgement must not erase the newer edge")

        // The payload that carried the new state is acknowledged.
        ChannelAckLedger.record([("health", "gated_by_user")], in: suite)
        XCTAssertFalse(dirty("gated_by_user"))
    }

    func testARetainedPayloadIsSentAgainEvenWhenTheStateFlippedBackToTheAcknowledgedOne() {
        let suite = UserDefaults(suiteName: "channel-ack-test-\(UUID().uuidString)")!
        ChannelAckLedger.record([("health", "active")], in: suite)
        // Health goes off: the payload is retained and its send fails.
        suite.set("{retained}", forKey: ChannelAckLedger.pendingPayloadKey)
        XCTAssertTrue(ChannelAckLedger.isDirty(current: "gated_by_user", acked: "active"))
        // Health goes back on before the next tick: current == acknowledged, no edge, level recent.
        let dirtyNow = ChannelAckLedger.isDirty(current: "active", acked: suite.string(forKey: ChannelAckLedger.key("health")))
        XCTAssertFalse(dirtyNow, "the ABA flip hides the edge from the dirty check")
        let pending = suite.string(forKey: ChannelAckLedger.pendingPayloadKey) != nil
        XCTAssertTrue(ChannelAckLedger.sendEligible(edge: dirtyNow, level: false, hasPending: pending),
                      "the retained payload must still go out on the next tick, not wait for the hourly level")
        suite.removeObject(forKey: ChannelAckLedger.pendingPayloadKey)   // acknowledged
        XCTAssertFalse(ChannelAckLedger.sendEligible(edge: false, level: false,
                       hasPending: suite.string(forKey: ChannelAckLedger.pendingPayloadKey) != nil))
    }

    /// A first start() held on the shared finalization barrier, an OFF, then an explicit ON.
    /// `secondOff` adds a newer OFF while that ON is still waiting.
    private func runHeldStart(secondOff: Bool) async -> (onEndedAfterOldStart: Bool?, userStopped: Bool) {
        var release: CheckedContinuation<Void, Never>?
        AudioFinalizationQueue.shared.enqueue { await withCheckedContinuation { release = $0 } }
        await Task.yield()

        let engine = AudioRecordingEngine()
        var oldStartReturned = false
        let oldStart = Task { @MainActor in
            try? await engine.start()
            oldStartReturned = true
        }
        await Task.yield()
        engine.cancelPendingStart()                      // OFF 1

        var onEndedAfterOldStart: Bool?
        let explicitOn = Task { @MainActor in
            try? await engine.start()                    // the ON, waiting on the old start
            onEndedAfterOldStart = oldStartReturned
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(onEndedAfterOldStart, "the ON must wait for the old start, not return at once as if started")
        if secondOff { engine.cancelPendingStart() }     // OFF 2 while the ON waits

        release?.resume()
        await oldStart.value
        await explicitOn.value
        let userStopped = engine.userStopped
        engine.stop(intentional: false)
        return (onEndedAfterOldStart, userStopped)
    }

    func testAnExplicitOnWaitsForTheOldStartAndAnOffThatArrivesWhileItWaitsStillWins() async {
        let plain = await runHeldStart(secondOff: false)
        XCTAssertEqual(plain.onEndedAfterOldStart, true, "the ON returns only after the old start ended")
        XCTAssertFalse(plain.userStopped, "and it then really started (stop flag cleared)")

        let withOff2 = await runHeldStart(secondOff: true)
        XCTAssertEqual(withOff2.onEndedAfterOldStart, true)
        XCTAssertTrue(withOff2.userStopped, "OFF 2 invalidated the waiting ON: it must not take a fresh generation and start")
    }
}
