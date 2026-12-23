import AVFoundation
import FluidAudio
import Observation
import OSLog
import SwiftData
import UIKit

/// Central orchestrator: AVAudioEngine tap -> RingBuffer -> RMS -> VAD -> ChunkWriter.
@Observable
@MainActor
final class AudioRecordingEngine {

    // MARK: - Public State

    enum RecordingState: String {
        case idle
        case listening
        case recording
        case paused
    }

    private(set) var state: RecordingState = .idle
    private(set) var currentRMS: Float = 0
    private(set) var vadProbability: Float = 0
    private(set) var chunksRecorded: Int = 0

    var isRecording: Bool { state == .recording }

    var currentChunkDuration: TimeInterval {
        guard let start = currentChunkStartedAt else { return 0 }
        return Date().timeIntervalSince(start)
    }

    // MARK: - Dependencies

    private let settings = AppSettings.shared
    private let sessionManager = AudioSessionManager.shared
    private let chunkFileManager = ChunkFileManager.shared

    // MARK: - Audio Pipeline

    private let audioEngine = AVAudioEngine()
    // The tap writes at the hardware rate (48 kHz), so 3 s of pre-margin needs 144,000 samples;
    // the 48,000 default held one second and silently shortened the pre-margin too.
    private let ringBuffer = RingBuffer(capacity: 144_000)
    private var vadService: VADService?
    private var audioConverter: AudioConverter?
    private var preprocessor = AudioPreprocessor()

    // MARK: - Chunk State

    private var currentWriter: ChunkWriter?
    private var currentChunkURL: URL?
    private var currentChunkStartedAt: Date?
    private var audioReservationToken: UUID?
    private var chunkSampleTime: CMTime = .zero
    private var segmentBuffer: [Float] = []

    // MARK: - Pending Buffer (short chunk deferral)

    private var pendingSegmentBuffer: [Float] = []
    private var pendingChunkStartedAt: Date?
    /// Clock readings for a derived capture interval (see AudioCaptureEvidence). A chunk
    /// assembled from a held short chunk has no reconstructable interval.
    /// Next ring-buffer sample to append to the open chunk: every sample is written exactly once.
    private var chunkWriteIndex = 0
    /// Finalizing whatever was open when the engine last stopped; a new chunk waits for it.
    private let lifecycle = AudioLifecycleOwnership(queue: AudioFinalizationQueue.shared)
    private var captureGeneration: AudioCaptureGeneration { lifecycle.generation }
    private let tapAdmission = AudioTapAdmission()
    private var captureHardwareRate: Double = 48_000
    private var finalizations: AudioFinalizationQueue { lifecycle.queue }
    private var chunkClockAtStart: Date?
    private var chunkPreRollSamples: Int?
    private var chunkLastWriteAt: Date?
    private var chunkIsMerged = false
    private let pendingTimeout: TimeInterval = 120.0

    private struct DetachedChunk {
        let writer: ChunkWriter
        let url: URL
        let startedAt: Date
        let samples: [Float]
        let captureClock: Date?
        let capturePreRoll: Int?
        let captureLastWrite: Date?
        let wasMerged: Bool
        let reservation: UUID?
        let rmsSum: Float
        let rmsCount: Int
        let vadSum: Float
        let vadCount: Int
        let vadPeak: Float
        let voiceMaxRun: Int
        let voiceFrameCount: Int
        let voiceTotalFrames: Int
        let noiseFloorRMS: Float
    }

    private struct DetachedPending {
        let samples: [Float]
        let startedAt: Date
    }

    // MARK: - VAD State

    private var silenceStart: Date?
    private var processingTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var resumeRetryTask: Task<Void, Never>?
    private var isRestarting = false

    // MARK: - Per-Chunk Quality Metrics

    private var chunkRMSSum: Float = 0
    private var chunkRMSCount: Int = 0
    private var chunkVADPeak: Float = 0
    private var chunkVADSum: Float = 0
    private var chunkVADCount: Int = 0

    // MARK: - Voice Island Metrics (for upload filtering)

    private var voiceIslandCurrentRun: Int = 0
    private var voiceIslandMaxRun: Int = 0
    private var voiceIslandFrameCount: Int = 0
    private var voiceIslandTotalFrames: Int = 0
    private var voiceIslandGapCount: Int = 0 // consecutive non-voice frames (for gap fill)
    private let voiceIslandGapFillMax: Int = 3 // fill gaps up to 300ms

    // MARK: - Zombie Engine Detection

    private var zombieSilenceCount: Int = 0
    private var engineStartTime: Date = .distantPast

    /// Since when the engine has been held although its input is muted (see
    /// `AudioRecoveryPolicy`), nil when it is not. Read by the audio state signal.
    private var inputMutedSince: Date?
    var isInputMuted: Bool { inputMutedSince != nil }

    /// Since when an interruption reported by iOS has been open, nil once iOS reported its
    /// end or capture runs again.
    private var interruptionBeganAt: Date?
    var isInterruptionOverdue: Bool {
        AudioRecoveryPolicy.isInterruptionOverdue(since: interruptionBeganAt, now: Date())
    }
    private(set) var userStopped: Bool = false

    // MARK: - Restart Failure Tracking

    private var consecutiveRestartFailures: Int = 0
    private let maxRestartBeforeRecreate: Int = 5

    /// True while AVAudioSession activation is being rejected with -50
    /// (cannotInterruptOthers) — a structural background block. While set, recovery
    /// stops hammering fresh activations and waits for an activatable trigger (route
    /// change / foreground / watchdog) instead. Cleared on any successful resume.
    private var activationBlocked = false
    /// Why iOS is refusing to hand the audio session back (nil when it is not). Read by
    /// the audio state signal.
    private(set) var activationBlockReason: String?
    var isActivationBlocked: Bool { activationBlocked }
    private var cannotInterruptOthersFailures = 0
    private var nextActivationRetryAt: Date = .distantPast
    private let activationRetryBackoff: [TimeInterval] = [10, 30, 60, 120, 300]

    /// Set true when `installTap` raises NSException — engine instance is poisoned and
    /// internal `audioEngine.reset()` + retry cannot recover. HealthMonitor reads this
    /// flag and triggers full engine recreate via `RecordingViewModel`.
    private(set) var engineNeedsRecreate: Bool = false

    /// Earliest time HealthMonitor may recreate after a background media-services reset.
    /// Foreground recovery ignores this deadline.
    private(set) var engineRecreateNotBefore: Date?

    // MARK: - Consecutive Voice Frame Guard

    private var consecutiveVoiceFrames: Int = 0
    private let requiredConsecutiveFrames: Int = 3 // 300ms at 100ms intervals

    // MARK: - Adaptive Noise Floor

    /// How far into the microphone stream the detector has listened, so each tick can
    /// hand it exactly the audio it has not heard yet.
    private var vadReadIndex = 0
    private var noiseFloorRMS: Float = 0.002
    private let noiseFloorAlpha: Float = 0.05 // smoothing factor
    private let noiseFloorMultiplier: Float = 1.2 // threshold = floor * multiplier (lowered for better distant speech capture)
    private let noiseFloorCap: Float = 0.01 // prevent runaway in noisy environments (meetings, cafes)

    // MARK: - SwiftData

    private var modelContainer: ModelContainer?

    // MARK: - Logging

    private let logger = Logger(subsystem: "com.example.recall", category: "RecordingEngine")
    private let activity = ActivityLogger.shared

    // MARK: - Constants

    private let targetSampleRate: Int = 16_000
    private let tapBufferSize: AVAudioFrameCount = 4096

    // MARK: - Init

    init() {}

    func setModelContainer(_ container: ModelContainer) {
        self.modelContainer = container
    }

    // MARK: - Start / Stop

    private var isStarting = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    /// The generation a `start()` in flight is holding. Exposed so the OFF path can be tested.
    var startGenerationToken: UUID { captureGeneration.token }

    /// An OFF that arrives while a first `start()` is still suspended (finalization wait, VAD
    /// load) and the engine therefore reads idle: invalidate that start so it returns instead
    /// of installing the tap. Nothing else is touched; a later explicit start takes a fresh token.
    func cancelPendingStart() {
        _ = lifecycle.beginStop()
        userStopped = true
    }

    func start() async throws {
        // Bind to the engine generation before any waiting: an OFF that arrives later must
        // cancel this start too. A start already suspended (finalization wait, VAD load) is
        // joined, not raced and not dropped: this call resumes when that start really ends.
        let generation = captureGeneration.token
        while isStarting {
            await withCheckedContinuation { startWaiters.append($0) }
            guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        }
        isStarting = true
        defer {
            isStarting = false
            let waiters = startWaiters
            startWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        await finalizations.wait()
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        guard state == .idle || state == .paused else {
            logger.warning("Cannot start from state: \(self.state.rawValue)")
            return
        }
        userStopped = false

        // Configure audio session
        try sessionManager.configure()

        // Setup interruption callbacks
        sessionManager.onInterruptionBegan = { [weak self] in
            Task { @MainActor in
                self?.handleInterruptionBegan()
            }
        }
        sessionManager.onInterruptionEnded = { [weak self] shouldResume in
            Task { @MainActor in
                self?.handleInterruptionEnded(shouldResume: shouldResume)
            }
        }

        // Setup route change callback
        sessionManager.onRouteChanged = { [weak self] reason in
            Task { @MainActor in
                self?.handleRouteChange(reason: reason)
            }
        }

        // Setup media services reset callback (mediaserverd restart invalidates
        // every audio object — engine instance can never recover in place)
        sessionManager.onMediaServicesReset = { [weak self] in
            Task { @MainActor in
                self?.handleMediaServicesReset()
            }
        }

        // Initialize VAD
        if vadService == nil {
            let service = try await VADService()
            guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
            vadService = service
        }

        // Initialize audio converter for resampling
        if audioConverter == nil {
            audioConverter = AudioConverter()
        }

        await vadService?.reset()
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        // Reset only after all old inference and finalization have joined.
        ringBuffer.reset()

        // Setup audio engine tap (Phase A: format-validated install)
        let inputNode = audioEngine.inputNode
        let hwFormat: AVAudioFormat
        do {
            hwFormat = try safeInstallTap(on: inputNode, source: "start")
        } catch AudioFormatError.installTapException(let reason) {
            // installTap NSException = engine instance is poisoned. Don't schedule
            // same-engine retry; let HealthMonitor recreate the engine via VM.
            activity.log(.error, "start hit installTap NSException — engine poisoned, escalating to HealthMonitor (\(reason))")
            activity.log(.error, snapshotAudioState(prefix: "start installTap exception"))
            engineNeedsRecreate = true
            consecutiveRestartFailures += 1
            state = .idle
            throw AudioFormatError.installTapException(reason)
        } catch {
            // The caller retries with a new engine. A second retry from in here would start
            // capture without the watchdog and end the caller's.
            activity.log(.error, snapshotAudioState(prefix: "start failed"))
            throw error
        }
        let hwSampleRate = hwFormat.sampleRate
        captureHardwareRate = hwSampleRate

        logger.info("Hardware sample rate: \(hwSampleRate) Hz, channels: \(hwFormat.channelCount)")

        audioEngine.prepare()
        try audioEngine.start()

        state = .listening
        noteCaptureRunning()
        lastInputPortUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        logger.info("Recording engine started, listening for voice")
        activity.log(.state, "Engine started — Listening (\(Int(hwSampleRate))Hz, buf=\(tapBufferSize))")

        // Start silent playback + NowPlaying to keep iOS from killing our session
        BackgroundKeepAlive.shared.start()

        // Start the processing loop
        startProcessingLoop()

        // Start watchdog timer (safety net for silent failures)
        startWatchdog()
    }

    /// Stop the engine.
    /// - Parameter intentional: `true` only for true user-initiated stops (UI Stop button).
    ///   When `false` (default), this is an internal teardown for recreate/retry — `userStopped`
    ///   is NOT set so HealthMonitor/resumeAfterInterruption can still recover, and
    ///   `BackgroundKeepAlive` is NOT stopped (otherwise retry storms become self-amplifying).
    func stop(intentional: Bool = false) {
        watchdogTask?.cancel()
        watchdogTask = nil
        resumeRetryTask?.cancel()
        resumeRetryTask = nil
        stopCaptureAndFinalize()
        endInputMute(outcome: "engine stopped")
        interruptionBeganAt = nil
        state = .idle
        currentRMS = 0
        vadProbability = 0
        silenceStart = nil
        if intentional {
            userStopped = true
            BackgroundKeepAlive.shared.stop()
            logger.info("Recording engine stopped (user)")
            activity.log(.state, "Engine stopped (user)")
        } else {
            logger.info("Recording engine stopped (internal)")
            activity.log(.state, "Engine stopped (internal)")
        }
    }

    /// The tap is removed before draining its accepted tail, using the rate captured at
    /// installation (the input node may already report a different route's rate).
    private func stopCaptureAndFinalize() {
        lifecycle.beginStop()
        let oldProcessing = processingTask
        oldProcessing?.cancel()
        processingTask = nil
        tapAdmission.close()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        writeCurrentAudioToChunk()
        let detachedChunk = detachCurrentChunk()
        if detachedChunk != nil { activity.log(.chunk, "Stop: finalizing the chunk in progress") }
        // Capture ownership is now detached. The queued closure deliberately retains the
        // writer, buffers, reservation, and engine until every finish/gap operation ends.
        finalizations.enqueue { [self, detachedChunk] in
            await oldProcessing?.value
            await vadService?.reset()
            if let detachedChunk { await detachedChunk.finish { [self] in await finishDetachedChunk($0) } }
            if let detachedPending = detachPendingChunk() { await finishDetachedPending(detachedPending) }
        }
    }

    private func detachCurrentChunk() -> AudioFinalizationOwner<DetachedChunk>? {
        guard let writer = currentWriter, let url = currentChunkURL, let startedAt = currentChunkStartedAt else { return nil }
        let detached = DetachedChunk(writer: writer, url: url, startedAt: startedAt,
            samples: segmentBuffer, captureClock: chunkIsMerged ? nil : chunkClockAtStart,
            capturePreRoll: chunkIsMerged ? nil : chunkPreRollSamples,
            captureLastWrite: chunkIsMerged ? nil : chunkLastWriteAt, wasMerged: chunkIsMerged,
            reservation: audioReservationToken, rmsSum: chunkRMSSum, rmsCount: chunkRMSCount,
            vadSum: chunkVADSum, vadCount: chunkVADCount, vadPeak: chunkVADPeak,
            voiceMaxRun: voiceIslandMaxRun, voiceFrameCount: voiceIslandFrameCount,
            voiceTotalFrames: voiceIslandTotalFrames,
            noiseFloorRMS: noiseFloorRMS)
        currentWriter = nil
        currentChunkURL = nil
        currentChunkStartedAt = nil
        audioReservationToken = nil
        segmentBuffer = []
        chunkSampleTime = .zero
        chunkIsMerged = false
        return AudioFinalizationOwner(detached) {
            if let reservation = detached.reservation { OriginalCapacity.shared.releaseAudioChunk(reservation) }
        }
    }

    private func detachPendingChunk() -> DetachedPending? {
        guard !pendingSegmentBuffer.isEmpty, let startedAt = pendingChunkStartedAt else { return nil }
        let detached = DetachedPending(samples: pendingSegmentBuffer, startedAt: startedAt)
        pendingSegmentBuffer = []
        pendingChunkStartedAt = nil
        return detached
    }

    // MARK: - Processing Loop

    /// Watchdog is immortal — never cancelled except by stop().
    /// It survives restartEngine() failures and keeps retrying forever.
    private func startWatchdog() {
        guard watchdogTask == nil else { return } // don't double-start
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let generation = self.captureGeneration.token
                try? await Task.sleep(nanoseconds: 10_000_000_000) // 10s
                guard !Task.isCancelled, !self.userStopped else { return }
                // A route restart may advance the generation without cancelling
                // this immortal task. Skip only the stale cycle, not the watchdog.
                guard self.captureGeneration.acceptsActive(generation, stopped: self.userStopped) else { continue }

                // Heartbeat: always log watchdog cycle for liveness monitoring
                let route = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType.rawValue ?? "none"
                let hwFmt = self.audioEngine.inputNode.outputFormat(forBus: 0)
                let sr = hwFmt.sampleRate > 0 ? Int(hwFmt.sampleRate) : -1
                self.activity.log(.state, "WD \(self.state.rawValue) eng=\(self.audioEngine.isRunning) ka=\(BackgroundKeepAlive.shared.isPlaying) \(sr)Hz \(route) rms=\(String(format: "%.3f", self.currentRMS)) nf=\(String(format: "%.3f", self.noiseFloorRMS)) vad=\(String(format: "%.2f", self.vadProbability))")

                switch self.state {
                case .listening, .recording:
                    // Check audio engine is still running
                    if !self.audioEngine.isRunning {
                        self.logger.warning("Watchdog: audioEngine not running, restarting")
                        self.activity.log(.error, "Watchdog: audioEngine stopped — restarting")
                        self.zombieSilenceCount = 0
                        self.restartEngine()
                        continue
                    }

                    // Check BackgroundKeepAlive is still playing
                    if !BackgroundKeepAlive.shared.isPlaying {
                        self.logger.warning("Watchdog: BackgroundKeepAlive not playing, resuming")
                        self.activity.log(.error, "Watchdog: KeepAlive stopped — resuming")
                        BackgroundKeepAlive.shared.resumePlayback()
                    }

                    // Check ring buffer is receiving data
                    let silentDuration = Date().timeIntervalSince(self.ringBuffer.lastWriteTime)
                    if silentDuration > 10 {
                        self.logger.warning("Watchdog: no audio data for \(Int(silentDuration))s, restarting engine")
                        self.activity.log(.error, "Watchdog triggered — no data for \(Int(silentDuration))s, restarting")
                        self.zombieSilenceCount = 0
                        self.restartEngine()
                        continue
                    }

                    // Check for zombie engine (tap running but producing only silence/zeros)
                    // Skip during 60s grace period after engine start (tap needs warmup)
                    let engineAge = Date().timeIntervalSince(self.engineStartTime)
                    if engineAge > 60 {
                        let recentSamples = self.ringBuffer.read(lastSamples: 1600) // 100ms at 16kHz
                        let recentRMS = RMSCalculator.rms(of: recentSamples)
                        if recentRMS < 0.0001 {
                            self.zombieSilenceCount += 1
                            switch AudioRecoveryPolicy.mutedInput(
                                silentCycles: self.zombieSilenceCount,
                                appActive: ConnectivityMonitor.shared.isAppActive) {
                            case .none:
                                break
                            case .hold:
                                self.beginInputMute()
                            case .restart:
                                self.activity.log(.error, "Watchdog: zombie engine (RMS~0 for \(self.zombieSilenceCount * 10)s) — force restart")
                                self.zombieSilenceCount = 0
                                self.endInputMute(outcome: "restarting in the foreground")
                                self.restartEngine()
                                continue
                            }
                        } else {
                            self.zombieSilenceCount = 0
                            self.endInputMute(outcome: "input returned by itself")
                        }
                    }

                case .idle:
                    if self.userStopped {
                        // User explicitly stopped — don't auto-restart
                        break
                    }
                    // Engine died (e.g. resume failed) — try full restart
                    self.logger.warning("Watchdog: engine idle, attempting full restart")
                    self.activity.log(.error, "Watchdog: engine idle — attempting restart")
                    self.restartEngine()

                case .paused:
                    switch self.pausedAction {
                    case .waitForInterruptionEnd:
                        // Neither the keep-alive nor the engine may touch the session until
                        // iOS ends the interruption, or that end never comes.
                        break
                    case .retryBlocked:
                        // Keep the silent keepalive warm so the session doesn't go cold
                        // while blocked, and try a single gated activation each cycle
                        // (10s cadence = sparse, not a storm) until a trigger lands.
                        BackgroundKeepAlive.shared.resumePlayback()
                        self.resumeWhenActivatable(reason: "watchdog")
                    case .forceResume:
                        BackgroundKeepAlive.shared.resumePlayback()
                        self.logger.warning("Watchdog: engine stuck in paused, force-resuming")
                        self.activity.log(.error, "Watchdog: stuck paused — force-resuming")
                        self.resumeAfterInterruption()
                    }
                }
            }
        }
    }

    private func startProcessingLoop() {
        // Start listening from now, with no memory of the audio either side of the
        // break: the model's state describes a sentence, and there is no sentence
        // spanning a stopped microphone.
        vadReadIndex = ringBuffer.totalWritten

        // Cancel any existing processing task to prevent double-running
        processingTask?.cancel()
        processingTask = nil

        processingTask = Task { [weak self] in
            guard let self else { return }
            // Process in ~100ms intervals
            let intervalNs: UInt64 = 100_000_000

            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalNs)
                } catch {
                    break
                }
                await self.processCurrentAudio()
            }
        }
    }

    private func processCurrentAudio() async {
        let generation = captureGeneration.token
        guard state == .listening || state == .recording else { return }

        // Flush pending buffer if it has been held too long (send short chunk rather than lose it)
        if state == .listening, !pendingSegmentBuffer.isEmpty, let pendingStart = pendingChunkStartedAt {
            if Date().timeIntervalSince(pendingStart) >= pendingTimeout {
                let pendingDuration = Double(pendingSegmentBuffer.count) / Double(targetSampleRate)
                logger.info("Pending timeout — force-finalizing held chunk (\(pendingDuration, format: .fixed(precision: 1))s)")
                activity.log(.chunk, "Pending timeout — force-finalize \(String(format: "%.1f", pendingDuration))s")
                await forceFinalizePendingBuffer()
                guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
            }
        }

        // Take only what has arrived since the last tick. Silero carries state from one
        // window to the next, so it has to hear the microphone exactly once, in order:
        // re-scoring overlapping windows was what made its answers meaningless.
        let hwRate = captureHardwareRate
        let (rawSamples, nextIndex) = ringBuffer.read(after: vadReadIndex)
        vadReadIndex = nextIndex
        guard !rawSamples.isEmpty else { return }

        // Resample to 16kHz for RMS + VAD
        let samples16k: [Float]
        let hwSampleRate = hwRate
        if Int(hwSampleRate) != targetSampleRate, let converter = audioConverter {
            do {
                samples16k = try converter.resample(rawSamples, from: hwSampleRate)
            } catch {
                logger.error("Resample failed: \(error.localizedDescription)")
                return
            }
        } else {
            samples16k = rawSamples
        }

        // Stage 1: RMS power gate (adaptive threshold)
        let rms = RMSCalculator.rms(of: Array(samples16k.suffix(targetSampleRate / 10)))
        currentRMS = rms

        // Update noise floor estimate during listening (silence)
        let effectiveThreshold: Float
        if state == .listening {
            noiseFloorRMS = min(
                noiseFloorRMS * (1 - noiseFloorAlpha) + rms * noiseFloorAlpha,
                noiseFloorCap
            )
            effectiveThreshold = max(noiseFloorRMS * noiseFloorMultiplier, settings.rmsThreshold)
        } else {
            effectiveThreshold = max(noiseFloorRMS * noiseFloorMultiplier, settings.rmsThreshold)
        }

        // Accumulate RMS during recording for quality metadata
        if state == .recording {
            chunkRMSSum += rms
            chunkRMSCount += 1
        }

        // Stage 2: Silero VAD. The quiet frames are fed too — that is how the model
        // hears a sentence end. The power gate only decides whether a frame may open a
        // chunk, it never withholds audio from the detector.
        let quiet = rms < effectiveThreshold
        guard let vadService else { return }
        do {
            let results = try await vadService.feed(samples16k)
            guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
            for result in results {
            guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
            vadProbability = result.probability

            // Accumulate VAD probability during recording
            if state == .recording {
                chunkVADSum += result.probability
                chunkVADCount += 1
                chunkVADPeak = max(chunkVADPeak, result.probability)

                // Voice island tracking (binary: prob >= vadThreshold = voice)
                voiceIslandTotalFrames += 1
                let isVoiceFrame = result.probability >= settings.vadThreshold
                if isVoiceFrame {
                    voiceIslandCurrentRun += 1
                    voiceIslandFrameCount += 1
                    voiceIslandGapCount = 0
                    voiceIslandMaxRun = max(voiceIslandMaxRun, voiceIslandCurrentRun)
                } else {
                    voiceIslandGapCount += 1
                    if voiceIslandCurrentRun > 0 && voiceIslandGapCount <= voiceIslandGapFillMax {
                        // Gap fill: treat short silence as continuation
                        voiceIslandCurrentRun += 1
                        voiceIslandMaxRun = max(voiceIslandMaxRun, voiceIslandCurrentRun)
                    } else {
                        voiceIslandCurrentRun = 0
                        voiceIslandGapCount = 0
                    }
                }
            }

            // Silero's own state machine owns the start and end of speech; the raw
            // probability only keeps a frame alive once it has begun.
            let vadPass: Bool
            switch result.event {
            case .speechStart: vadPass = !quiet
            case .speechEnd: vadPass = false
            case .none: vadPass = !quiet && result.probability >= settings.vadThreshold
            }

            if vadPass {
                if state == .listening {
                    consecutiveVoiceFrames += 1
                    if consecutiveVoiceFrames >= requiredConsecutiveFrames {
                        await handleVoiceDetected(generation: generation)
                    }
                    // else: keep counting, don't start yet
                } else {
                    // Already recording — treat as voice
                    await handleVoiceDetected(generation: generation)
                }
            } else {
                consecutiveVoiceFrames = 0
                await handleSilence(generation: generation)
            }
            }
        } catch {
            logger.error("VAD processing error: \(error.localizedDescription)")
            activity.log(.error, "VAD error: \(error.localizedDescription)")
        }
    }

    // MARK: - State Transitions

    private func handleVoiceDetected(generation: UUID) async {
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        silenceStart = nil
        consecutiveVoiceFrames = 0

        switch state {
        case .listening:
            // Transition: listening -> recording
            logger.info("Voice detected, starting recording")
            activity.log(.vad, "Voice detected — RMS=\(String(format: "%.3f", currentRMS)) VAD=\(String(format: "%.2f", vadProbability))")
            await startNewChunk(generation: generation)
            guard captureGeneration.accepts(generation), !Task.isCancelled, currentWriter != nil else { return }
            state = .recording
            activity.log(.state, "Recording started")

        case .recording:
            // Continue recording; write current audio
            writeCurrentAudioToChunk()

            // Check chunk duration limit
            if let startedAt = currentChunkStartedAt,
               Date().timeIntervalSince(startedAt) >= settings.chunkDurationSeconds {
                logger.info("Chunk duration exceeded, splitting")
                activity.log(.chunk, "Chunk duration limit — splitting")
                await splitChunk(generation: generation)
            }

        default:
            break
        }
    }

    private func handleSilence(generation: UUID) async {
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        guard state == .recording else { return }

        if silenceStart == nil {
            silenceStart = Date()
        }

        // Still write audio during post-margin
        writeCurrentAudioToChunk()

        // Check silence timeout
        if let silenceStart, Date().timeIntervalSince(silenceStart) >= settings.silenceTimeout {
            logger.info("Silence timeout reached, stopping recording")
            activity.log(.vad, "Silence \(String(format: "%.1f", settings.silenceTimeout))s — finalizing chunk")
            await finalizeCurrentChunk()
            guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
            state = .listening
            self.silenceStart = nil
            vadProbability = 0
            activity.log(.state, "Back to Listening")
        }
    }

    // MARK: - Chunk Lifecycle

    private func startNewChunk(generation: UUID) async {
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        await finalizations.waitExisting()
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        guard let reservation = await lifecycle.acquire(generation: generation,
            reserve: { await OriginalCapacity.shared.reserveAudioChunk() },
            release: { OriginalCapacity.shared.releaseAudioChunk($0) }) else {
            activity.log(.state, "Audio capture admission did not acquire a reservation")
            return
        }
        guard captureGeneration.accepts(generation), !Task.isCancelled else {
            OriginalCapacity.shared.releaseAudioChunk(reservation)
            return
        }
        UserDefaults.standard.set(Date(), forKey: AudioStateSignal.lastChunkKey)
        // Use pending chunk's timestamp if available (preserves original timing for voicelog merge)
        let clockNow = Date()
        let effectiveStart = pendingChunkStartedAt ?? clockNow
        let url = await chunkFileManager.generateChunkURL(startedAt: effectiveStart)
        guard captureGeneration.accepts(generation), !Task.isCancelled else {
            OriginalCapacity.shared.releaseAudioChunk(reservation)
            return
        }

        chunkIsMerged = pendingChunkStartedAt != nil || !pendingSegmentBuffer.isEmpty
        chunkClockAtStart = clockNow
        chunkPreRollSamples = 0
        chunkLastWriteAt = nil
        let writer = ChunkWriter(outputURL: url, sampleRate: targetSampleRate,
            maximumOutputBytes: HubDeliveryService.shared.isEnabled(.audioOriginal)
                ? OriginalCapacity.maximumAudioOriginalBytes : nil)
        do {
            try writer.start()
        } catch {
            OriginalCapacity.shared.releaseAudioChunk(reservation)
            logger.error("Failed to start chunk writer: \(error.localizedDescription)")
            if HubDeliveryService.shared.isEnabled(.audioOriginal) {
                await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "original_writer_start_failed")
            }
            return
        }

        audioReservationToken = reservation
        currentWriter = writer
        currentChunkURL = url
        currentChunkStartedAt = effectiveStart
        chunkSampleTime = .zero
        segmentBuffer = []
        preprocessor = AudioPreprocessor(sampleRate: Double(targetSampleRate))

        // Reset per-chunk quality metrics
        chunkRMSSum = 0
        chunkRMSCount = 0
        chunkVADSum = 0
        chunkVADCount = 0
        chunkVADPeak = 0
        voiceIslandCurrentRun = 0
        voiceIslandMaxRun = 0
        voiceIslandFrameCount = 0
        voiceIslandTotalFrames = 0
        voiceIslandGapCount = 0

        // Prepend pending buffer from previous short chunk
        if !pendingSegmentBuffer.isEmpty {
            let pendingDuration = Double(pendingSegmentBuffer.count) / Double(targetSampleRate)
            logger.info("Prepending pending buffer (\(pendingDuration, format: .fixed(precision: 1))s) to new chunk")
            activity.log(.chunk, "Prepend pending \(String(format: "%.1f", pendingDuration))s")
            segmentBuffer.append(contentsOf: pendingSegmentBuffer)
            pendingSegmentBuffer = []
            pendingChunkStartedAt = nil
        }

        // Write pre-margin from ring buffer (preprocessed)
        let hwRate = captureHardwareRate
        let (preMarginSamples, preMarginEnd) = ringBuffer.readLast(Int(settings.preMarginSeconds * hwRate))
        chunkWriteIndex = preMarginEnd
        if !preMarginSamples.isEmpty {
            var samples16k: [Float]
            if Int(hwRate) != targetSampleRate, let converter = audioConverter {
                guard let converted = try? converter.resample(preMarginSamples, from: hwRate) else {
                    activity.log(.error, "Pre-roll resample failed — recording gap")
                    Task { await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "preroll_resample_failed") }
                    samples16k = []
                    preprocessor.process(&samples16k)
                    segmentBuffer.append(contentsOf: samples16k)
                    logger.warning("Starting chunk without invalid pre-roll")
                    return
                }
                samples16k = converted
            } else {
                samples16k = preMarginSamples
            }
            chunkPreRollSamples = samples16k.count
            preprocessor.process(&samples16k)
            segmentBuffer.append(contentsOf: samples16k)
        }

        logger.info("New chunk started: \(url.lastPathComponent)")
        activity.log(.chunk, "New chunk: \(url.lastPathComponent)")
    }

    private func writeCurrentAudioToChunk() {
        guard currentWriter != nil else { return }

        let hwRate = captureHardwareRate
        // Everything that arrived since the last write, not just the latest 100 ms: the loop
        // runs every ~240 ms, so a fixed window kept about 42% of the audio (measured
        // 2026-10-06, written/elapsed 0.41-0.42 on every chunk).
        let (rawSamples, nextIndex, skipped) = ringBuffer.readAfter(chunkWriteIndex)
        chunkWriteIndex = nextIndex
        if skipped > 0 {
            // The loop fell further behind than the ring holds: this audio is gone.
            activity.log(.chunk, "Chunk audio gap: \(skipped) samples overwritten before they were written")
        }
        guard !rawSamples.isEmpty else { return }

        var samples16k: [Float]
        if Int(hwRate) != targetSampleRate, let converter = audioConverter {
            guard let converted = try? converter.resample(rawSamples, from: hwRate) else {
                activity.log(.error, "Chunk resample failed — recording gap")
                Task { await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "chunk_resample_failed") }
                return
            }
            samples16k = converted
        } else {
            samples16k = rawSamples
        }

        preprocessor.process(&samples16k)
        segmentBuffer.append(contentsOf: samples16k)
        chunkLastWriteAt = Date()
    }

    private func finalizeCurrentChunk() async {
        guard let detached = detachCurrentChunk() else { return }
        await detached.finish { [self] in await finishDetachedChunk($0) }
    }

    private func finishDetachedChunk(_ chunk: DetachedChunk) async {
        var samples = chunk.samples
        let duration = Double(samples.count) / Double(targetSampleRate)
        guard duration > 0.5, !samples.isEmpty else {
            _ = await chunk.writer.finish()
            try? FileManager.default.removeItem(at: chunk.url)
            return
        }
        if duration < settings.minChunkDurationSeconds {
            pendingSegmentBuffer.append(contentsOf: samples)
            if pendingChunkStartedAt == nil { pendingChunkStartedAt = chunk.startedAt }
            _ = await chunk.writer.finish()
            try? FileManager.default.removeItem(at: chunk.url)
            return
        }
        AudioPreprocessor.normalizeSegment(&samples)
        var offset = 0
        var sampleTime: CMTime = .zero
        while offset < samples.count {
            let end = min(offset + targetSampleRate, samples.count)
            let batch = Array(samples[offset..<end])
            chunk.writer.appendSamples(batch, at: sampleTime)
            sampleTime = CMTimeAdd(sampleTime, CMTime(value: CMTimeValue(batch.count), timescale: CMTimeScale(targetSampleRate)))
            offset = end
        }
        let result = await chunk.writer.finish()
        if chunk.writer.hasWriteFailure {
            pendingSegmentBuffer.append(contentsOf: samples)
            if pendingChunkStartedAt == nil { pendingChunkStartedAt = chunk.startedAt }
            await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "original_write_failed")
            return
        }
        guard result.fileSize > 0, result.duration >= 1.0 else {
            try? FileManager.default.removeItem(at: chunk.url)
            return
        }
        let avgRMS = chunk.rmsCount > 0 ? chunk.rmsSum / Float(chunk.rmsCount) : 0
        let avgVAD = chunk.vadCount > 0 ? chunk.vadSum / Float(chunk.vadCount) : 0
        await saveChunkRecord(url: chunk.url, startedAt: chunk.startedAt, duration: result.duration,
            fileSize: result.fileSize, avgRMS: avgRMS, vadAvgProb: avgVAD, noiseFloorRMS: chunk.noiseFloorRMS,
            maxContinuousVoiceMs: chunk.voiceMaxRun * 100,
            voiceFrameRatio: chunk.voiceTotalFrames > 0 ? Float(chunk.voiceFrameCount) / Float(chunk.voiceTotalFrames) : 0,
            maxVadProb: chunk.vadPeak, captureClockAtStart: chunk.captureClock,
            capturePreRollSamples: chunk.capturePreRoll, captureLastWriteAt: chunk.captureLastWrite)
        chunksRecorded += 1
        activity.log(.chunk, "Finalized: \(chunk.url.lastPathComponent) \(String(format: "%.1f", result.duration))s \(result.fileSize / 1024)KB")
        if chunk.wasMerged {
            activity.log(.chunk, "Capture: merged chunk, interval not derivable")
        } else if let clock = chunk.captureClock, let last = chunk.captureLastWrite, let preRoll = chunk.capturePreRoll {
            let elapsed = last.timeIntervalSince(clock) + Double(preRoll) / Double(targetSampleRate)
            activity.log(.chunk, "Capture: derived preroll=\(preRoll) elapsed=\(String(format: "%.1f", elapsed))s written=\(String(format: "%.1f", result.duration))s")
        }
    }

    private func finishDetachedPending(_ pending: DetachedPending) async {
        let duration = Double(pending.samples.count) / Double(targetSampleRate)
        guard duration >= 3.0 else { return }
        guard let reservation = await OriginalCapacity.shared.reserveAudioChunk() else {
            pendingSegmentBuffer = pending.samples
            pendingChunkStartedAt = pending.startedAt
            await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "pending_capacity_exhausted")
            return
        }
        defer { OriginalCapacity.shared.releaseAudioChunk(reservation) }
        let url = await chunkFileManager.generateChunkURL(startedAt: pending.startedAt)
        let writer = ChunkWriter(outputURL: url, sampleRate: targetSampleRate,
            maximumOutputBytes: HubDeliveryService.shared.isEnabled(.audioOriginal) ? OriginalCapacity.maximumAudioOriginalBytes : nil)
        do { try writer.start() } catch {
            pendingSegmentBuffer = pending.samples
            pendingChunkStartedAt = pending.startedAt
            await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "pending_original_start_failed")
            return
        }
        var samples = pending.samples
        AudioPreprocessor.normalizeSegment(&samples)
        var offset = 0
        var sampleTime: CMTime = .zero
        while offset < samples.count {
            let end = min(offset + targetSampleRate, samples.count)
            let batch = Array(samples[offset..<end])
            writer.appendSamples(batch, at: sampleTime)
            sampleTime = CMTimeAdd(sampleTime, CMTime(value: CMTimeValue(batch.count), timescale: CMTimeScale(targetSampleRate)))
            offset = end
        }
        let result = await writer.finish()
        if writer.hasWriteFailure {
            pendingSegmentBuffer = pending.samples
            pendingChunkStartedAt = pending.startedAt
            await HubDeliveryService.shared.recordGap(route: .audioOriginal, reason: "pending_original_write_failed")
            return
        }
        guard result.fileSize > 0, result.duration >= 1.0 else { try? FileManager.default.removeItem(at: url); return }
        await saveChunkRecord(url: url, startedAt: pending.startedAt, duration: result.duration, fileSize: result.fileSize, noiseFloorRMS: noiseFloorRMS)
        chunksRecorded += 1
        activity.log(.chunk, "Pending finalized: \(url.lastPathComponent) \(String(format: "%.1f", result.duration))s")
    }

    /// Force-finalize the pending buffer as a standalone chunk. Detach before the first await.
    private func forceFinalizePendingBuffer() async {
        guard let pending = detachPendingChunk() else { return }
        await finishDetachedPending(pending)
    }

    private func splitChunk(generation: UUID) async {
        await finalizeCurrentChunk()
        guard captureGeneration.accepts(generation), !Task.isCancelled else { return }
        await startNewChunk(generation: generation)
    }

    // MARK: - SwiftData Persistence

    private func saveChunkRecord(url: URL, startedAt: Date, duration: TimeInterval, fileSize: Int64, avgRMS: Float = 0, vadAvgProb: Float = 0, noiseFloorRMS: Float = 0, maxContinuousVoiceMs: Int = 0, voiceFrameRatio: Float = 0, maxVadProb: Float = 0,
                                 captureClockAtStart: Date? = nil, capturePreRollSamples: Int? = nil, captureLastWriteAt: Date? = nil) async {
        guard let modelContainer else {
            logger.error("ModelContainer not set, cannot save chunk record")
            return
        }

        let context = ModelContext(modelContainer)
        let chunk = AudioChunk(
            filePath: url.path,
            fileName: url.lastPathComponent,
            startedAt: startedAt,
            duration: duration,
            fileSize: fileSize,
            avgRMS: avgRMS,
            vadAvgProb: vadAvgProb,
            noiseFloorRMS: noiseFloorRMS,
            maxContinuousVoiceMs: maxContinuousVoiceMs,
            voiceFrameRatio: voiceFrameRatio,
            maxVadProb: maxVadProb
        )
        chunk.captureClockAtStart = captureClockAtStart
        chunk.capturePreRollSamples = capturePreRollSamples
        chunk.captureLastWriteAt = captureLastWriteAt
        context.insert(chunk)

        do {
            try context.save()
            logger.info("Saved AudioChunk record: \(chunk.fileName)")
            Task { @MainActor in UploadManager.shared.wake() }
        } catch {
            logger.error("Failed to save AudioChunk: \(error.localizedDescription)")
        }
    }

    // MARK: - Route Change Handling

    /// Track current input port to detect input-side route changes
    private var lastInputPortUID: String?

    private func handleRouteChange(reason: AVAudioSession.RouteChangeReason) {
        switch reason {
        case .oldDeviceUnavailable, .newDeviceAvailable:
            // While blocked on a background activation, a route change usually means
            // the blocking other-audio is gone (e.g. HFP->builtIn fallback) — retry now.
            if activationBlocked {
                resumeWhenActivatable(reason: "routeChange")
                return
            }
            guard state == .listening || state == .recording else { return }

            // Only restart if the input route actually changed (ignore output-only changes
            // like connecting/disconnecting A2DP headphones)
            let currentInputUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
            if currentInputUID == lastInputPortUID {
                activity.log(.state, "Route change (output only) — no restart needed")
                return
            }
            lastInputPortUID = currentInputUID

            logger.info("Route change detected (reason=\(reason.rawValue)), input changed — restarting engine")
            activity.log(.state, "Route change (input) — restarting engine")

            restartEngine()

        default:
            break
        }
    }

    // MARK: - Media Services Reset Handling

    private func handleMediaServicesReset() {
        // All audio objects are invalid — in-place restart can never succeed.
        // Reuse the poisoned-instance escalation: HealthMonitor polls every 5s
        // and performs a full engine recreate via RecordingViewModel.
        guard !userStopped else { return }
        logger.error("Media services reset — flagging engine for full recreate")
        activity.log(.error, "Media services reset — engine invalid, escalating to full recreate")

        stopCaptureAndFinalize()
        endInputMute(outcome: "media services reset")
        interruptionBeganAt = nil

        // Discard the invalidated keep-alive player so the recreate path builds
        // a fresh one instead of trusting a stale isPlaying from a dead instance.
        BackgroundKeepAlive.shared.stop()

        if ConnectivityMonitor.shared.isAppActive {
            engineRecreateNotBefore = nil
        } else {
            let delay = Double.random(in: 30...60)
            engineRecreateNotBefore = Date().addingTimeInterval(delay)
            activity.log(.state, "Media services reset in background — delaying recreate by \(Int(delay))s")
        }
        engineNeedsRecreate = true
        state = .idle
    }

    // MARK: - Interruption Handling

    private func handleInterruptionBegan() {
        guard !userStopped, state != .idle else { return }
        interruptionBeganAt = Date()
        guard state == .listening || state == .recording else { return }
        logger.info("Handling interruption began, pausing")
        activity.log(.state, "Interruption — pausing (was \(state.rawValue))")

        stopCaptureAndFinalize()
        endInputMute(outcome: "interrupted")

        state = .paused
    }

    private func handleInterruptionEnded(shouldResume: Bool) {
        interruptionBeganAt = nil
        guard state == .paused else { return }

        if shouldResume {
            resumeAfterInterruption()
        } else {
            // Always-on app: force resume even when shouldResume=false (after 2s delay)
            logger.info("shouldResume=false, scheduling forced resume in 2s")
            activity.log(.state, "Interruption ended (shouldResume=false) — will force-resume in 2s")
            resumeRetryTask?.cancel()
            let generation = captureGeneration.token
            resumeRetryTask = Task { @MainActor [weak self] in
                guard let self, self.captureGeneration.acceptsActive(
                    generation, stopped: self.userStopped) else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard self.captureGeneration.acceptsActive(generation, stopped: self.userStopped),
                      self.state == .paused else { return }
                self.resumeAfterInterruption()
            }
        }
    }

    private func resumeAfterInterruption(attempt: Int = 1) {
        let generation = captureGeneration.token
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finalizations.resumeWhenReady(
                generation: self.captureGeneration, token: generation,
                stopped: { self.userStopped }, needsResume: { self.state == .paused },
                resume: { self.performResumeAfterInterruption(attempt: attempt) })
        }
    }

    private func performResumeAfterInterruption(attempt: Int = 1) {
        let maxAttempts = 3
        ringBuffer.reset()
        logger.info("Resuming after interruption (attempt \(attempt)/\(maxAttempts))")
        activity.log(.state, snapshotAudioState(prefix: "resume enter attempt=\(attempt)"))

        // On retry attempts, stop and reinstall tap (avoid reset to preserve sample rate)
        if attempt > 1 {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }

        do {
            try sessionManager.configure()

            // Every interruption closes the old tap before draining. Reinstall only
            // after its processing/finalization barrier has completed.
            do {
                let inputNode = audioEngine.inputNode
                do {
                    _ = try safeInstallTap(on: inputNode, source: "resume-attempt-\(attempt)")
                } catch AudioFormatError.installTapException(let reason) {
                    // Interruption recovery is a particularly NSException-prone path
                    // (audio session is still settling). Treat as poisoned and let
                    // HealthMonitor recreate.
                    activity.log(.error, "resume hit installTap NSException — engine poisoned, escalating to HealthMonitor (\(reason))")
                    activity.log(.error, snapshotAudioState(prefix: "resume installTap exception"))
                    engineNeedsRecreate = true
                    consecutiveRestartFailures += 1
                    state = .idle
                    return
                } catch {
                    activity.log(.error, snapshotAudioState(prefix: "resume invalid"))
                    consecutiveRestartFailures += 1
                    scheduleRecoveryRetry(reason: "resume invalid format")
                    return
                }
                audioEngine.prepare()
            }

            try audioEngine.start()
            state = .listening
            noteCaptureRunning()
            startProcessingLoop()
            BackgroundKeepAlive.shared.resumePlayback()
            activity.log(.state, "Resumed after interruption — Listening (attempt \(attempt))")
        } catch {
            if AudioSessionManager.isActivationRefused(error) {
                // bg cold activate is structurally rejected (-50). Fresh-activation
                // retries are wasted in the background, so stop the storm. Stay
                // .paused (NOT .idle — that would trip HealthMonitor into a
                // recreate -> cold-activate loop) and wait for an activatable trigger;
                // the immortal watchdog's .paused branch is the guaranteed floor.
                markActivationBlocked(context: "resume", error: error)
                logger.warning("Resume blocked — cannotInterruptOthers (background)")
                return
            }
            logger.error("Resume attempt \(attempt) failed: \(error.localizedDescription)")
            activity.log(.error, "Resume failed (attempt \(attempt)/\(maxAttempts)): \(error.audioDiagnostic) \(AudioSessionSnapshot.describe())")

            if attempt < maxAttempts {
                // Exponential backoff: 2s, 4s, 8s
                let delaySec = 2.0 * pow(2.0, Double(attempt - 1))
                let delayNs = UInt64(delaySec * 1_000_000_000)
                activity.log(.state, "Retry resume in \(Int(delaySec))s...")
                resumeRetryTask?.cancel()
                let generation = captureGeneration.token
                resumeRetryTask = Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration.acceptsActive(
                        generation, stopped: self.userStopped) else { return }
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard self.captureGeneration.acceptsActive(generation, stopped: self.userStopped) else { return }
                    // Still need recovery? (not manually restarted)
                    guard self.state == .paused || self.state == .idle else { return }
                    self.resumeAfterInterruption(attempt: attempt + 1)
                }
            } else {
                // All retries exhausted — full restart (more aggressive than resumeAfterInterruption)
                activity.log(.error, "All \(maxAttempts) resume attempts failed — attempting full restartEngine()")
                restartEngine()
            }
        }
    }

    /// Single gated activation retry, fired by an event that suggests the session may
    /// now be activatable (route change, foreground, watchdog). No-ops unless we're
    /// actually blocked, so it can be called liberally without storming.
    func resumeWhenActivatable(reason: String) {
        guard activationBlocked, state == .paused, !userStopped,
              pausedAction != .waitForInterruptionEnd else { return }

        if reason == "routeChange" || reason == "foreground" {
            resetActivationBackoff()
        } else if Date() < nextActivationRetryAt {
            return
        }

        activity.log(.state, "resume trigger (\(reason)) — retrying activation")
        resumeAfterInterruption(attempt: 1)
    }

    private var pausedAction: AudioRecoveryPolicy.PausedAction {
        AudioRecoveryPolicy.paused(
            interruptionOpen: interruptionBeganAt != nil,
            appActive: ConnectivityMonitor.shared.isAppActive,
            activationBlocked: activationBlocked)
    }

    /// The app came to the front: settle at once whatever the background had to leave alone.
    func recoverOnForeground() {
        guard !userStopped else { return }
        switch AudioRecoveryPolicy.foreground(
            paused: state == .paused, activationBlocked: activationBlocked,
            interruptionOpen: interruptionBeganAt != nil, inputMuted: isInputMuted) {
        case .none:
            break
        case .retryBlocked:
            resumeWhenActivatable(reason: "foreground")
        case .resumeInterrupted:
            activity.log(.state, "Foreground: interruption still open — resuming")
            resumeAfterInterruption()
        case .restartMuted:
            endInputMute(outcome: "restarting in the foreground")
            restartEngine()
        }
    }

    /// Every path that gets the engine capturing ends here.
    private func noteCaptureRunning() {
        engineStartTime = Date()
        zombieSilenceCount = 0
        interruptionBeganAt = nil
        inputMutedSince = nil
        clearActivationBlock()
    }

    private func beginInputMute() {
        guard inputMutedSince == nil else { return }
        inputMutedSince = Date()
        activity.log(.state, "Input muted — holding the engine instead of restarting \(AudioSessionSnapshot.describe())")
    }

    private func endInputMute(outcome: String) {
        guard let since = inputMutedSince else { return }
        inputMutedSince = nil
        activity.log(.state, "Input mute over after \(Int(Date().timeIntervalSince(since)))s — \(outcome)")
    }

    private func markActivationBlocked(context: String, error: Error) {
        activationBlocked = true
        activationBlockReason = AudioSessionManager.activationRefusal(error)
        state = .paused
        cannotInterruptOthersFailures += 1
        let index = min(cannotInterruptOthersFailures - 1, activationRetryBackoff.count - 1)
        let delay = activationRetryBackoff[index]
        nextActivationRetryAt = Date().addingTimeInterval(delay)
        activity.log(.state, "\(context) blocked — \(activationBlockReason ?? "refused") (bg), retry in \(Int(delay))s (failure=\(cannotInterruptOthersFailures))")
    }

    private func resetActivationBackoff() {
        cannotInterruptOthersFailures = 0
        nextActivationRetryAt = .distantPast
    }

    private func clearActivationBlock() {
        activationBlocked = false
        activationBlockReason = nil
        resetActivationBackoff()
    }

    // MARK: - Engine Restart (shared by route change + watchdog)

    /// Restart engine. Does NOT touch watchdog — watchdog is immortal.
    /// Avoids audioEngine.reset() which destroys inputNode and creates 16kHz replacement.
    func restartEngine() {
        // Every restart is a stop/start boundary. Detach and join the old capture lane
        // before touching the tap, ring buffer, or VAD state.
        stopCaptureAndFinalize()
        let restartGeneration = captureGeneration.token
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finalizations.wait()
            guard self.captureGeneration.accepts(restartGeneration), !self.userStopped else { return }
            self.performRestart()
        }
    }

    private func performRestart() {
        // Prevent re-entrant restarts (watchdog + route change racing)
        guard !isRestarting else {
            activity.log(.state, "restartEngine skipped — already restarting")
            return
        }
        // If the engine instance is already poisoned, same-instance restart will keep
        // raising NSException. Defer to HealthMonitor-driven full recreate.
        guard !engineNeedsRecreate else {
            activity.log(.state, "restartEngine skipped — engine needs recreate")
            return
        }
        isRestarting = true
        defer { isRestarting = false }

        ringBuffer.reset()
        activity.log(.state, snapshotAudioState(prefix: "restart enter"))

        // Cancel existing processing (but NOT watchdog)
        processingTask?.cancel()
        processingTask = nil

        // Stop engine and remove tap (preserve inputNode by NOT calling reset)
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()

        // Re-setup and start (Phase A: safeInstallTap throws on bad format)
        do {
            try sessionManager.configure()

            let inputNode = audioEngine.inputNode
            let hwFormat = try safeInstallTap(on: inputNode, source: "restart-soft")
            let hwSampleRate = hwFormat.sampleRate

            activity.log(.state, "Restart: format \(Int(hwSampleRate))Hz ch=\(hwFormat.channelCount)")

            audioEngine.prepare()
            try audioEngine.start()
            state = .listening
            noteCaptureRunning()
            startProcessingLoop()
            BackgroundKeepAlive.shared.resumePlayback()

            consecutiveRestartFailures = 0
            activity.log(.state, "Engine restarted — Listening (\(Int(hwSampleRate))Hz)")
            activity.log(.state, snapshotAudioState(prefix: "restart done"))
        } catch AudioFormatError.installTapException(let reason) {
            // installTap NSException = engine instance is poisoned. `audioEngine.reset()`
            // + retry on the same instance has been observed to keep raising the exception
            // and trap recovery in an internal 2/4/8/15s loop while HealthMonitor's 30s
            // window misses the .idle state due to short-lived .listening flips.
            // Escalate to HealthMonitor for full engine recreate instead.
            engineNeedsRecreate = true
            consecutiveRestartFailures += 1
            state = .idle
            activity.log(.error, "Soft restart hit installTap NSException — engine poisoned, escalating to HealthMonitor (\(reason))")
            activity.log(.error, snapshotAudioState(prefix: "installTap exception"))
        } catch {
            if AudioSessionManager.isActivationRefused(error) {
                // -50 in background is not a poisoned engine — don't hard-reset or
                // count it toward recreate. Park .paused and wait for a trigger.
                markActivationBlocked(context: "restart", error: error)
                return
            }
            // If stop+start fails, try with full reset as last resort
            activity.log(.error, "Soft restart failed: \(error.audioDiagnostic), trying hard reset")
            activity.log(.error, snapshotAudioState(prefix: "soft fail"))
            audioEngine.reset()
            do {
                try sessionManager.configure()
                let inputNode = audioEngine.inputNode
                let hwFormat = try safeInstallTap(on: inputNode, source: "restart-hard")
                let hwSampleRate = hwFormat.sampleRate
                activity.log(.state, "Hard reset format: \(Int(hwSampleRate))Hz")

                audioEngine.prepare()
                try audioEngine.start()
                state = .listening
                noteCaptureRunning()
                startProcessingLoop()
                BackgroundKeepAlive.shared.resumePlayback()
                consecutiveRestartFailures = 0
                activity.log(.state, "Engine restarted (hard) — Listening (\(Int(hwSampleRate))Hz)")
                activity.log(.state, snapshotAudioState(prefix: "restart done (hard)"))
            } catch AudioFormatError.installTapException(let reason) {
                // Same exception class on hard path — same conclusion: poisoned, recreate.
                engineNeedsRecreate = true
                consecutiveRestartFailures += 1
                state = .idle
                activity.log(.error, "Hard restart hit installTap NSException — engine poisoned, escalating to HealthMonitor (\(reason))")
                activity.log(.error, snapshotAudioState(prefix: "installTap exception (hard)"))
            } catch {
                if AudioSessionManager.isActivationRefused(error) {
                    // -50 in background — park .paused, don't escalate to recreate.
                    markActivationBlocked(context: "restart", error: error)
                    return
                }
                consecutiveRestartFailures += 1
                logger.error("Failed to restart engine: \(error.localizedDescription)")
                activity.log(.error, "Engine restart failed (\(consecutiveRestartFailures)/\(maxRestartBeforeRecreate)): \(error.audioDiagnostic) \(AudioSessionSnapshot.describe())")
                state = .idle
                if consecutiveRestartFailures >= maxRestartBeforeRecreate {
                    activity.log(.error, "Engine restart failed \(consecutiveRestartFailures)x — needs full recreate by HealthMonitor")
                    engineNeedsRecreate = true
                }
                activity.log(.error, snapshotAudioState(prefix: "hard fail"))
                scheduleRecoveryRetry(reason: "restart hard failed")
            }
        }
    }

    // MARK: - installTap Safety / Recovery (Phase A)

    private enum AudioFormatError: Error {
        case invalidFormat(sampleRate: Double, channels: AVAudioChannelCount)
        case invalidSessionCategory(String)
        case noInputRoute
        case invalidSessionState(sampleRate: Double, ioBuffer: TimeInterval)
        /// installTap raised NSException — engine instance is poisoned, must be recreated.
        case installTapException(String)
    }

    private func safeInstallTap(on inputNode: AVAudioInputNode, source: String) throws -> AVAudioFormat {
        // Gate 1: session must be in .playAndRecord. SoloAmbient = iOS default = recall lost
        // its session config (e.g. setActive failed earlier). Installing a tap in this state
        // raises NSException because input bus has no route.
        let session = AVAudioSession.sharedInstance()
        let cat = session.category
        guard cat == .playAndRecord else {
            activity.log(.error, "Bad session category [src=\(source)] cat=\(cat.rawValue) — abort installTap")
            throw AudioFormatError.invalidSessionCategory(cat.rawValue)
        }

        // Gate 2: must have an input route. installTap on a route-less input bus raises NSException
        // even when the cached hwFormat looks valid.
        guard !session.currentRoute.inputs.isEmpty else {
            activity.log(.error, "No input route [src=\(source)] — abort installTap")
            throw AudioFormatError.noInputRoute
        }

        // Gate 3: session state itself must be valid. Zero sampleRate or ioBufferDuration is a
        // sign the session was configured but not yet activated, or activation failed silently.
        let sessSR = session.sampleRate
        let sessBuf = session.ioBufferDuration
        guard sessSR > 0, sessBuf > 0 else {
            activity.log(.error, "Bad session state [src=\(source)] sr=\(sessSR) buf=\(sessBuf) — abort installTap")
            throw AudioFormatError.invalidSessionState(sampleRate: sessSR, ioBuffer: sessBuf)
        }

        // Gate 4: hardware format must report non-zero sr/ch. Cached value can lie about route
        // status, so this is the last-line check before installTap.
        let hwFormat = inputNode.outputFormat(forBus: 0)
        let sr = hwFormat.sampleRate
        let ch = hwFormat.channelCount

        activity.log(.state, "installTap pre [src=\(source)] sr=\(sr) ch=\(ch) fmt=\(hwFormat.commonFormat.rawValue)")

        guard sr > 0, ch > 0 else {
            activity.log(.error, "Invalid hwFormat [src=\(source)] sr=\(sr) ch=\(ch) — abort installTap")
            throw AudioFormatError.invalidFormat(sampleRate: sr, channels: ch)
        }

        tapAdmission.close()
        inputNode.removeTap(onBus: 0)
        captureHardwareRate = sr
        let tapToken = tapAdmission.open()
        let admission = tapAdmission
        let ring = ringBuffer

        // Phase B last-line defense: even after all the gates above, AVAudioEngine can still
        // raise NSException from installTap (route flicker, contention with another app, etc).
        // The Obj-C bridge converts NSException into a Swift-catchable throw via NSError out-param,
        // which Swift presents as `throws` (no `error:` argument).
        do {
            try InstallTapBridge.installTap(
                on: inputNode,
                bus: 0,
                bufferSize: tapBufferSize,
                format: hwFormat,
                block: { buffer, _ in
                    guard let channelData = buffer.floatChannelData else { return }
                    let samples = Array(UnsafeBufferPointer(start: channelData[0], count: Int(buffer.frameLength)))
                    admission.write(samples, token: tapToken, to: ring)
                }
            )
        } catch {
            tapAdmission.close()
            let reason = (error as NSError).localizedDescription
            activity.log(.error, "installTap NSException [src=\(source)] \(reason) — engine must be recreated")
            throw AudioFormatError.installTapException(reason)
        }
        return hwFormat
    }

    private func scheduleRecoveryRetry(reason: String) {
        // If engine is poisoned (installTap NSException, or repeated hard failures),
        // skip same-engine retry entirely. HealthMonitor's 30s loop will recreate
        // the engine instance, which is the only path that can actually recover.
        if engineNeedsRecreate {
            activity.log(.state, "Recovery skipped — engine needs recreate (HealthMonitor will recreate)")
            return
        }
        let attempt = consecutiveRestartFailures
        let delaySec: Double
        switch attempt {
        case ..<2: delaySec = 2
        case 2:    delaySec = 4
        case 3:    delaySec = 8
        default:   delaySec = 15
        }
        activity.log(.state, "Recovery scheduled in \(Int(delaySec))s (reason=\(reason), failures=\(attempt))")

        resumeRetryTask?.cancel()
        let generation = captureGeneration.token
        resumeRetryTask = Task { @MainActor [weak self] in
            guard let self, self.captureGeneration.acceptsActive(
                generation, stopped: self.userStopped) else { return }
            try? await Task.sleep(for: .seconds(delaySec))
            guard self.captureGeneration.acceptsActive(generation, stopped: self.userStopped) else { return }
            guard !self.engineNeedsRecreate else { return }
            self.restartEngine()
        }
    }

    private func snapshotAudioState(prefix: String) -> String {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        let inPort = route.inputs.first?.portType.rawValue ?? "none"
        let outPort = route.outputs.first?.portType.rawValue ?? "none"
        let cat = session.category.rawValue
        let mode = session.mode.rawValue
        let sr = session.sampleRate
        let buf = session.ioBufferDuration
        let mic = sessionManager.desiredMicMode.rawValue
        let other = session.isOtherAudioPlaying
        return "\(prefix) cat=\(cat) mode=\(mode) sr=\(sr) buf=\(buf) in=\(inPort) out=\(outPort) mic=\(mic) other=\(other)"
    }
}
