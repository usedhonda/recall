import AVFoundation
import Foundation
import Observation
import SwiftData
import WidgetKit
import OSLog

@Observable
@MainActor
final class RecordingViewModel {
    /// App-lifetime instance. The Control Center toggle arrives as a Darwin
    /// notification handled in AppDelegate, which outlives the SwiftUI scene.
    static let shared = RecordingViewModel()

    private let logger = Logger(subsystem: "com.recall", category: "RecordingVM")

    var engine: AudioRecordingEngine?
    private var lastModelContainer: ModelContainer?
    /// An ON from Control Center arrived before the scene handed over the container.
    private var onAwaitsContainer = false
    var isRecording: Bool { engine?.state == .recording }
    var isListening: Bool { engine?.state == .listening }
    /// Recording lane is live. Explicitly false when no engine exists yet — a nil
    /// engine used to read as "active", so a silent launch showed the Audio toggle ON
    /// while nothing was recording, and toggling ON became a no-op.
    var isActive: Bool { engine.map { $0.state != .idle } ?? false }
    var currentRMS: Float { engine?.currentRMS ?? 0 }
    var vadProbability: Float { engine?.vadProbability ?? 0 }
    var state: AudioRecordingEngine.RecordingState { engine?.state ?? .idle }
    var chunksRecorded: Int { engine?.chunksRecorded ?? 0 }
    var currentChunkDuration: TimeInterval { engine?.currentChunkDuration ?? 0 }
    var errorMessage: String?

    // Stop/start invalidate suspended recording work without cancelling an
    // independent settings selection. Mic requests also supersede older requests.
    let recordingOperationGeneration = AudioCaptureGeneration()
    private var micSwitchGeneration = UUID()

    func acceptsRecordingOperation(_ generation: UUID) -> Bool {
        recordingOperationGeneration.acceptsActive(
            generation, stopped: RecordingStateManager.shared.userStopIntent)
    }

    // MARK: - Mic Mode

    var currentMicMode: MicMode {
        AudioSessionManager.shared.desiredMicMode
    }

    func switchMicMode(_ mode: MicMode) async {
        let operation = recordingOperationGeneration.token
        let micRequest = UUID()
        micSwitchGeneration = micRequest
        let mgr = AudioSessionManager.shared
        mgr.setDesiredMicMode(mode)
        // Saving the selection is independent of permission to restart Audio.
        AppSettings.shared.preferredMicMode = mode.rawValue
        guard acceptsRecordingOperation(operation) else { return }
        var appliedMode = mode

        do {
            // a. Reconfigure session with new mode
            try mgr.configure()

            // b. Select target input explicitly
            switch mode {
            case .builtIn:
                let builtIn = mgr.availableInputs.first { $0.portType == .builtInMic }
                try mgr.setPreferredInput(builtIn)

            case .bluetoothHFP:
                // BT HFP port may not appear immediately — retry
                var btPort: AVAudioSessionPortDescription?
                for _ in 0..<10 {
                    btPort = mgr.availableInputs.first { $0.portType == .bluetoothHFP }
                    if btPort != nil { break }
                    try await Task.sleep(for: .milliseconds(200))
                    guard acceptsRecordingOperation(operation),
                          micSwitchGeneration == micRequest else { return }
                }
                guard acceptsRecordingOperation(operation),
                      micSwitchGeneration == micRequest else { return }
                if let btPort {
                    try mgr.setPreferredInput(btPort)
                } else {
                    // BT mic not found — fall back to built-in
                    appliedMode = .builtIn
                    mgr.setDesiredMicMode(.builtIn)
                    try mgr.configure()
                    let builtIn = mgr.availableInputs.first { $0.portType == .builtInMic }
                    try mgr.setPreferredInput(builtIn)
                    ActivityLogger.shared.log(.error, "BT mic not found — using built-in")
                }
            }

            // c. Persist
            AppSettings.shared.preferredMicMode = appliedMode.rawValue

            // d. Recreate only while this request still owns the recording lane.
            guard acceptsRecordingOperation(operation),
                  micSwitchGeneration == micRequest else { return }
            if let container = lastModelContainer {
                engine?.stop()
                engine = nil
                engine = AudioRecordingEngine()
                engine?.setModelContainer(container)
                try await engine?.start()
                guard acceptsRecordingOperation(operation),
                      micSwitchGeneration == micRequest else { return }
                errorMessage = nil
            }

        } catch {
            guard acceptsRecordingOperation(operation),
                  micSwitchGeneration == micRequest else { return }
            logger.error("switchMicMode failed: \(error)")
            ActivityLogger.shared.log(.error, "Mic switch failed: \(error.localizedDescription)")
        }
    }

    func restorePreferredMicMode() async {
        let saved = MicMode(rawValue: AppSettings.shared.preferredMicMode) ?? .builtIn
        if saved != .builtIn {
            await switchMicMode(saved)
        }
    }

    // MARK: - Music Auto-Switch (BT mic ↔ built-in)

    private var musicSwitchTask: Task<Void, Never>?

    private func startMusicAutoSwitch() {
        musicSwitchTask?.cancel()
        musicSwitchTask = Task { [weak self] in
            let nowPlaying = TelemetryService.shared.nowPlayingManager
            var wasPlaying = nowPlaying.isPlaying
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                let isPlaying = nowPlaying.isPlaying
                guard isPlaying != wasPlaying else { continue }
                wasPlaying = isPlaying

                let savedMode = MicMode(rawValue: AppSettings.shared.preferredMicMode) ?? .builtIn
                guard savedMode == .bluetoothHFP else { continue }

                if isPlaying {
                    // Music started → temporarily switch to built-in (stereo)
                    let mgr = AudioSessionManager.shared
                    mgr.setDesiredMicMode(.builtIn)
                    try? mgr.configure()
                    let builtIn = mgr.availableInputs.first { $0.portType == .builtInMic }
                    try? mgr.setPreferredInput(builtIn)
                    self.engine?.restartEngine()
                    ActivityLogger.shared.log(.state, "Auto-switch: music → stereo + built-in mic")
                } else {
                    // Music stopped → restore BT mic
                    await self.switchMicMode(.bluetoothHFP)
                    ActivityLogger.shared.log(.state, "Auto-switch: music stopped → BT mic restored")
                }
            }
        }
    }

    private let maxStartRetries = 3
    private var retryTask: Task<Void, Never>?
    private var retryLadder: RecordingRetryLadder?
    private var healthCheckTask: Task<Void, Never>?

    /// The Audio toggle in the app, switched on. With `turnOff` and the Control Center switch it
    /// is the only writer of the owner's switch.
    func turnOn(modelContainer: ModelContainer) async {
        RecordingStateManager.shared.userStopIntent = false
        syncSharedState()
        await start(modelContainer: modelContainer)
    }

    /// The Audio toggle in the app, switched off.
    func turnOff() {
        RecordingStateManager.shared.userStopIntent = true
        stop()
    }

    /// Start capturing, unless a stop is stored: launches and recovery come through here too, and
    /// none of them may undo the owner's OFF.
    func start(modelContainer: ModelContainer) async {
        recordingOperationGeneration.invalidate()
        let operation = recordingOperationGeneration.token
        lastModelContainer = modelContainer
        // This start takes over from a retry loop left waiting by an earlier one.
        retryTask?.cancel()
        retryTask = nil
        for attempt in 1...maxStartRetries {
            guard mayContinue(operation) else { return }
            do {
                if engine == nil {
                    engine = AudioRecordingEngine()
                    engine?.setModelContainer(modelContainer)
                }
                try await engine?.start()
                guard mayContinue(operation) else { return }
                errorMessage = nil
                logger.info("Recording started")
                await restorePreferredMicMode()
                guard mayContinue(operation) else { return }

                // Resume upload queue if not already running
                if !UploadManager.shared.isUploading {
                    let context = ModelContext(modelContainer)
                    UploadManager.shared.startProcessing(modelContext: context)
                }

                syncSharedState()
                startHealthMonitor(modelContainer: modelContainer)
                startMusicAutoSwitch()
                return
            } catch {
                guard mayContinue(operation) else { return }
                logger.error("Engine start attempt \(attempt)/\(self.maxStartRetries) failed: \(error)")
                ActivityLogger.shared.log(.error, "ENGINE start failed (#\(attempt)): \(error)")
                if attempt < maxStartRetries {
                    // Reset engine for fresh retry
                    engine?.stop()
                    engine = nil
                    try? await Task.sleep(for: .seconds(2))
                } else {
                    errorMessage = error.localizedDescription
                    // Keep retrying in background every 10s
                    scheduleBackgroundRetry(modelContainer: modelContainer)
                }
            }
        }
    }

    /// False once a newer start or an OFF has taken over from this one.
    private func mayContinue(_ operation: UUID) -> Bool {
        recordingOperationGeneration.accepts(operation) && !carriedOutStoredOff()
    }

    /// Control Center stores its OFF before the notification reaches the app, so whoever finds it
    /// stored first carries it out. Left to the notification, the engine could go on capturing, and
    /// an ON that follows at once would find it running without a monitor.
    private func carriedOutStoredOff() -> Bool {
        guard !RecordingStateManager.shared.wantsRecording else { return false }
        stop()
        return true
    }

    private func scheduleBackgroundRetry(modelContainer: ModelContainer) {
        retryTask?.cancel()
        let operation = recordingOperationGeneration.token
        let ladder = RecordingRetryLadder()
        retryLadder = ladder
        retryTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let delaySec = await ladder.waitForNextAttempt()
                guard let self, !Task.isCancelled, self.mayContinue(operation) else { return }
                guard self.engine?.state == .idle else {
                    // Started by another path, a microphone switch for one: keep watch over it.
                    self.startHealthMonitor(modelContainer: modelContainer)
                    return
                }
                attempt += 1
                let lane = ladder.refusals > 0 ? "intLane=\(ladder.refusals)" : "normal"
                ActivityLogger.shared.log(.state, "Background retry #\(attempt) (delay=\(delaySec)s, \(lane))")
                self.engine?.stop()   // intentional: false — keepalive stays alive
                self.engine = nil
                self.engine = AudioRecordingEngine()
                self.engine?.setModelContainer(modelContainer)
                do {
                    try await self.engine?.start()
                    guard !Task.isCancelled, self.mayContinue(operation) else { return }
                    self.errorMessage = nil
                    ActivityLogger.shared.log(.state, "Background retry #\(attempt) SUCCESS")
                    if !UploadManager.shared.isUploading {
                        let context = ModelContext(modelContainer)
                        UploadManager.shared.startProcessing(modelContext: context)
                    }
                    self.syncSharedState()
                    self.startHealthMonitor(modelContainer: modelContainer)
                    self.startMusicAutoSwitch()
                    return
                } catch {
                    let desc = "\(error.audioDiagnostic) \(AudioSessionSnapshot.describe())"
                    let isIntConflict = AudioSessionManager.isActivationRefused(error)
                    ladder.noteFailure(refused: isIntConflict)
                    if isIntConflict {
                        ActivityLogger.shared.log(.error, "Background retry #\(attempt) failed: !int (cannotInterruptOthers) — long backoff lane=\(ladder.refusals)")
                    } else {
                        ActivityLogger.shared.log(.error, "Background retry #\(attempt) failed: \(desc)")
                    }
                }
            }
        }
    }

    /// Foreground nudge: ask the engine to recover now from whatever it could not recover
    /// from in the background (no-ops while it is capturing normally). When the engine never
    /// started, the retry loop owns the lane: end its wait instead of starting a second one.
    func recoverOnForeground() {
        guard RecordingStateManager.shared.wantsRecording else { return }
        retryLadder?.appOpened()
        engine?.recoverOnForeground()
    }

    /// Upper-level health monitor — independent of engine's internal watchdog.
    /// Detects engine death that the watchdog couldn't recover from and recreates the engine entirely.
    /// Polls every 5s. Triggers full recreate when:
    ///   - engine instance is nil, or
    ///   - `engineNeedsRecreate` flag is set (installTap NSException → poisoned instance), or
    ///   - engine has been idle without user-stop (fallback for non-exception failures).
    private func startHealthMonitor(modelContainer: ModelContainer) {
        healthCheckTask?.cancel()
        healthCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                guard !self.carriedOutStoredOff() else { return }

                guard let engine = self.engine else {
                    ActivityLogger.shared.log(.error, "HealthMonitor: engine is nil — recreating")
                    await self.start(modelContainer: modelContainer)
                    return
                }

                if engine.engineNeedsRecreate && !engine.userStopped {
                    if !ConnectivityMonitor.shared.isAppActive,
                       let notBefore = engine.engineRecreateNotBefore,
                       Date() < notBefore {
                        continue
                    }
                    ActivityLogger.shared.log(.error, "HealthMonitor: engine poisoned (installTap NSException) — full recreate")
                    self.engine?.stop()
                    self.engine = nil
                    await self.start(modelContainer: modelContainer)
                    return
                }

                if engine.state == .idle && !engine.userStopped {
                    ActivityLogger.shared.log(.error, "HealthMonitor: engine idle (not user-stopped) — full recreate")
                    self.engine?.stop()
                    self.engine = nil
                    await self.start(modelContainer: modelContainer)
                    return
                }
            }
        }
    }

    /// Invalidate start / retry work that is suspended while the engine is idle. Shared by
    /// `stop()` and an OFF that arrives with nothing running.
    private func cancelPendingRecordingWork() {
        recordingOperationGeneration.invalidate()
        musicSwitchTask?.cancel()
        musicSwitchTask = nil
        healthCheckTask?.cancel()
        healthCheckTask = nil
        retryTask?.cancel()
        retryTask = nil
    }

    private func stop() {
        cancelPendingRecordingWork()
        engine?.stop(intentional: true)
        AudioSessionManager.shared.deactivate()
        logger.info("Recording stopped")
        syncSharedState()
    }

    /// Control Center shows the owner's switch, also while recording is still trying to start.
    func syncSharedState() {
        RecordingStateManager.shared.isRecording = RecordingStateManager.shared.wantsRecording
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(
                ofKind: "com.example.recall.RecordingControl"
            )
        }
    }

    /// Remember the container so a toggle arriving outside the view tree can start, and carry out
    /// an ON that came before it.
    func setModelContainer(_ modelContainer: ModelContainer) {
        lastModelContainer = modelContainer
        guard onAwaitsContainer else { return }
        onAwaitsContainer = false
        Task { await handleExternalToggle() }
    }

    /// Apply the Control Center toggle. Every outcome is written to the activity log:
    /// a toggle that did nothing used to leave no trace at all.
    func handleExternalToggle(modelContainer: ModelContainer? = nil) async {
        // Both processes write what Control Center shows. The notification follows the other
        // one's write, so writing it here settles it.
        syncSharedState()
        let desired = RecordingStateManager.shared.wantsRecording
        let current = isActive

        guard desired != current else {
            if !desired {
                // Idle is not proof nothing is pending: a start may be suspended or waiting in
                // its retry back-off. Invalidate that work, and end what it leaves behind: the
                // silent player, and an audio session that would hold a Bluetooth route.
                cancelPendingRecordingWork()
                engine?.cancelPendingStart()
                if BackgroundKeepAlive.shared.isPlaying { BackgroundKeepAlive.shared.stop() }
                AudioSessionManager.shared.deactivate()
            }
            ActivityLogger.shared.log(.state, "External toggle: ignored — already \(current ? "recording" : "stopped")")
            return
        }

        if desired {
            guard let container = modelContainer ?? lastModelContainer else {
                onAwaitsContainer = true
                ActivityLogger.shared.log(.state, "External toggle: start waits for the model container")
                return
            }
            logger.info("External toggle: starting recording")
            ActivityLogger.shared.log(.state, "External toggle: starting recording")
            await start(modelContainer: container)
        } else {
            logger.info("External toggle: stopping recording")
            ActivityLogger.shared.log(.state, "External toggle: stopping recording")
            stop()
        }
    }
}
