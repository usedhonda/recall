import SwiftUI
import SwiftData

@main
struct RecallApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var recordingViewModel = RecordingViewModel.shared
    @State private var normalStartupStarted = false
    @State private var independentStreamsStarted = false

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([AudioChunk.self, MediaChunk.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(recordingViewModel)
                .task {
                    guard !TestLaunchBoundary.isTesting else { return }
                    SmartRingManager.shared.setForeground(scenePhase == .active)
                    recordingViewModel.setModelContainer(sharedModelContainer)
                    if !LaunchContext.launchedInBackground {
                        LaunchContext.markUserForeground()
                    }
                    guard !LaunchContext.shouldStaySilent else {
                        // Recording auto-start is suppressed while silent, but the
                        // independent streams (location, health, upload, media/glasses)
                        // follow only their own toggles and must still start.
                        QuietLaunchHandler.teardownForSilentLaunch()
                        await startIndependentStreams()
                        return
                    }
                    await runNormalStartup()
                }
                .onChange(of: scenePhase) { _, phase in
                    guard !TestLaunchBoundary.isTesting else { return }
                    // Data saver gate: foreground sends, background stays silent.
                    ConnectivityMonitor.shared.isAppActive = (phase == .active)
                    SmartRingManager.shared.setForeground(phase == .active)
                    guard phase == .active else { return }
                    Task { await HubConnectionMonitor.shared.foreground() }
                    LaunchContext.markUserForeground()
                    // Foreground is the moment iOS is most likely to grant setActive —
                    // nudge the engine to recover from a refused activation, an interruption
                    // that never ended, or a muted input. It does nothing over the owner's stop,
                    // and comes before the rule below: a process deployed over an OFF skips
                    // normal startup for good, also once the owner has turned recording on.
                    recordingViewModel.recoverOnForeground()
                    if LaunchContext.foregroundAction(
                        deploymentPreservesOff: LaunchContext.deploymentPreservesOff,
                        ownerStopped: RecordingStateManager.shared.userStopIntent) == .independentStreamsOnly {
                        // The owner's stop stands: leave the recording lane alone; every other
                        // stream still starts and drains, and the Wi-Fi name is still refreshed.
                        ConnectivityMonitor.shared.readSSID()
                        Task {
                            await startIndependentStreams()
                            await TelemetryUploader.shared.triggerUpload()
                        }
                        return
                    }
                    Task {
                        await runNormalStartup()
                        // Drain location samples queued while backgrounded.
                        await TelemetryUploader.shared.triggerUpload()
                    }
                }
        }
        .modelContainer(sharedModelContainer)
    }

    @MainActor
    private func runNormalStartup() async {
        // Reaching normal startup means we are foregrounded — mark active so the
        // first telemetry send isn't dropped by the data saver gate before the
        // scenePhase observer fires.
        ConnectivityMonitor.shared.isAppActive = true
        // iOS only hands over the Wi-Fi name in the foreground, and the only other place
        // that asks is the join transition — which almost always happens in the
        // background, where it answers nil. So the home/away signal the greetings lean on
        // had gone dead (no home classification at all on 2026-09-12). Every foreground
        // refreshes the name and its age.
        ConnectivityMonitor.shared.readSSID()
        guard !normalStartupStarted else { return }
        normalStartupStarted = true

        // Auto-start recording on launch (recording lane), in a task of its own: the
        // independent streams (location, health, upload, media/glasses) run regardless of the
        // recording lane, so they do not wait for how its first attempts turn out.
        recordingViewModel.syncSharedState()
        Task { await recordingViewModel.start(modelContainer: sharedModelContainer) }
        await startIndependentStreams()
    }

    /// Start the independent data streams (upload queue, connectivity, server
    /// health, telemetry, glasses handoff). These follow only their own toggles
    /// and run on both normal and silent launches — never gated by recording state.
    @MainActor
    private func startIndependentStreams() async {
        guard !independentStreamsStarted else { return }
        independentStreamsStarted = true

        // Auto-start upload queue on app launch
        let context = ModelContext(sharedModelContainer)
        UploadManager.shared.reconcileStuckUploads(modelContext: context)
        UploadManager.shared.retryFailed(modelContext: context)
        UploadManager.shared.startProcessing(modelContext: context)

        // Start connectivity monitoring
        ConnectivityMonitor.shared.start()

        // Start server health monitoring (probes upload server reachability)
        ServerHealthMonitor.shared.start()

        // Reset RMS threshold if too high for pocket/distant speech pickup
        if AppSettings.shared.rmsThreshold > 0.005 {
            AppSettings.shared.rmsThreshold = 0.002
        }

        // Reset min chunk duration to 2s (was 5s, too aggressive for short speech)
        if AppSettings.shared.minChunkDurationSeconds > 2.0 {
            AppSettings.shared.minChunkDurationSeconds = 2.0
        }

        // Force telemetry interval to 15s for max frequency
        if AppSettings.shared.telemetrySendInterval > 15 {
            AppSettings.shared.telemetrySendInterval = 15
        }

        // Restore each stream's own saved intent. Fresh-install defaults live in
        // AppSettings; launching the app must not replace an explicit OFF with ON.
        // Start telemetry (health + location)
        TelemetryService.shared.start()

        // Photo-library scan (PhotoScanCoordinator) retired: glasses photos now arrive
        // via the App Group handoff below (~0.3s) instead of the ~1h Photos-app sync
        // lag. The library scan is intentionally no longer started.

        // Glasses handoff follows the same saved switch as the top-screen toggle.
        // Retained media still drains independently of whether new capture is enabled.
        TelemetryService.shared.glassesHandoffReceiver.setModelContainer(sharedModelContainer)
        AppSettings.dropUnheededGlassesOff()
        if AppSettings.shared.glassesAutoImportEnabled {
            TelemetryService.shared.glassesHandoffReceiver.start()
        }
        MediaUploadManager.shared.startProcessing(modelContainer: sharedModelContainer)

        // Report per-channel on/off intent so the server can tell "user gated a
        // stream" from "device dead" (runs on both normal and silent launches).
        ChannelStatusReporter.shared.start()
    }
}
