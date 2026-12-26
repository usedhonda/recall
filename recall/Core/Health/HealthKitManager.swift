import Foundation
import HealthKit
import Observation
import UIKit

/// Manages HealthKit data queries and periodic summary sends
@MainActor
@Observable
final class HealthKitManager {
    private static let maxErrorHistoryCount = 5
    private static let errorDedupWindow: TimeInterval = 10

    // MARK: - Published State

    private(set) var lastSendResult: HealthSendResult = .none
    private(set) var lastSentTime: Date?
    private(set) var lastAcceptedAt: Date?
    private(set) var isAuthorized = false
    private(set) var errorHistory: [HealthNetworkError] = []
    private(set) var suppressedDuplicateErrors = 0
    private(set) var totalQueries = 0
    private(set) var totalSuccessfulSends = 0
    private(set) var totalSendErrors = 0
    private(set) var totalAuthorizationFailures = 0
    private(set) var lastQueryAt: Date?
    private(set) var latestHealthKitPayload: HealthPayload?
    private(set) var lastErrorAt: Date?
    private(set) var lastErrorMessage: String?

    // MARK: - Settings

    var isEnabled: Bool = false {
        didSet {
            AppSettings.shared.healthEnabled = isEnabled
            guard !isRestoring else { return }
            if isEnabled {
                ActivityLogger.shared.log(.health, "Health enabled")
                if isAuthorized { setupBackgroundDelivery() }
                startTimer()
                // Immediate first query
                Task {
                    await queryAndSend()
                }
            } else {
                ActivityLogger.shared.log(.health, "Health disabled")
                stopTimer()
                teardownObserverQueries()
            }
        }
    }

    // MARK: - Private Properties

    private let healthStore = HKHealthStore()
    private var timer: Timer?
    private var observerQueries: [HKObserverQuery] = []
    private var isRestoring = false

    // Observer wake tracking — key = HK identifier raw value (e.g. "HKQuantityTypeIdentifierHeartRate")
    private var observerWakeCounts: [String: Int] = [:]
    private var observerWakeLogTimer: Timer?

    // Debounce / coalesce HKObserverQuery wakes. Background-delivery is now
    // registered for low-frequency metrics too, and a single body-composition
    // app session can write multiple related samples in quick succession (mass
    // + body fat + lean + BMI). Without coalescing each one would trigger a
    // full queryAndSend cycle.
    private var lastObserverSendAt: Date = .distantPast
    private let observerDebounceInterval: TimeInterval = 600  // under the 900 s query window, so nothing is skipped
    private var pendingObserverSendTask: Task<Void, Never>?
    /// Supplementary poll only — new samples arrive via HKObserverQuery wakes.
    /// Decoupled from `telemetrySendInterval` (location's 15 s send floor):
    /// running ~18 HealthKit queries every 15 s drained the battery.
    private let sendInterval: TimeInterval = 900
    /// Re-POST an unchanged snapshot once this much time has passed (server
    /// keepalive). 40 min + the 15 min poll => effective ~45 min, under the PCE
    /// viewer's 60 min received-at freshness window (oc-general, 2026-09-11).
    private static let unchangedKeepaliveInterval: TimeInterval = 2400
    /// How far back sleep sessions and daily heart rate are rebuilt. Observed ring batches
    /// came about a week apart (docs/healthkit.md); this leaves room for one missed batch.
    nonisolated static let historyDays = 14
    private var isSyncingRawSamples = false
    private var lastPostedFingerprint: String?
    private var lastPostedAt: Date?
    private var acknowledgedBackgroundHealthIDs = Set<String>()
    private var acknowledgedBackgroundHealthFingerprints: [String: String] = [:]
    private var pendingBackgroundHealthFingerprints: [String: String] = [:]
    private var isSkippingForLock = false
    /// Guards against two queries running at once (launch fires the catch-up query and
    /// the first observer wake together), which POSTed the same snapshot twice.
    private var isQuerying = false
    private var protectedDataObserver: NSObjectProtocol?

    // MARK: - Initialization

    init() {
        TelemetryUploader.shared.healthAcknowledgmentHandler = { [weak self] deliveryID, fingerprint, source in
            self?.acknowledgeBackgroundHealth(deliveryID: deliveryID, fingerprint: fingerprint, source: source) ?? false
        }
    }

    /// Restore enabled state from AppSettings without triggering side effects
    /// (timer start / immediate query). Caller is responsible for starting the timer
    /// after authorization completes.
    func restoreSettings() {
        isRestoring = true
        let savedEnabled = AppSettings.shared.healthEnabled
        if savedEnabled && HKHealthStore.isHealthDataAvailable() {
            isEnabled = true
        }
        isRestoring = false
    }

    // MARK: - Authorization

    private var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = []

        let quantityTypes: [HKQuantityTypeIdentifier] = [
            .stepCount,
            .heartRate,
            .restingHeartRate,
            .heartRateVariabilitySDNN,
            .activeEnergyBurned,
            .basalEnergyBurned,
            .distanceWalkingRunning,
            .flightsClimbed,
            .oxygenSaturation,
            .respiratoryRate,
            .bodyMass,
            .bodyFatPercentage,
            .leanBodyMass,
            .bodyMassIndex,
            .bodyTemperature,
            .appleSleepingWristTemperature,
        ]

        for id in quantityTypes {
            if let type = HKQuantityType.quantityType(forIdentifier: id) {
                types.insert(type)
            }
        }

        if let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            types.insert(sleepType)
        }

        types.insert(HKWorkoutType.workoutType())

        return types
    }

    func requestAuthorization() async -> Bool {
        #if DEBUG
        // The simulator has no answered HealthKit permission, so the sheet covers the
        // whole app and the screen cannot be reviewed at all. Design work needs to see
        // the screen; this flag is only ever passed by the screenshot script.
        if ProcessInfo.processInfo.arguments.contains("--skip-health-auth") { return false }
        #endif
        guard HKHealthStore.isHealthDataAvailable() else {
            lastSendResult = .error("HealthKit not available")
            totalAuthorizationFailures += 1
            recordHealthError("HealthKit not available")
            return false
        }

        do {
            try await healthStore.requestAuthorization(toShare: [], read: readTypes)
            isAuthorized = true
            // Re-register bg delivery after auth — iOS may have silently disabled it
            // during long background kills or HealthKit permission state transitions.
            if isEnabled { setupBackgroundDelivery() }
            return true
        } catch {
            let message = "Authorization failed: \(error.localizedDescription)"
            lastSendResult = .error(message)
            totalAuthorizationFailures += 1
            recordHealthError(message)
            isAuthorized = false
            return false
        }
    }

    // MARK: - Background Delivery

    /// Set up HKObserverQuery + enableBackgroundDelivery for key health types.
    /// iOS will wake the app when new samples arrive, even if the process was killed.
    /// Safe to call multiple times — tears down existing observers and disables prior
    /// bg delivery before re-registering. Call from AppDelegate.didFinishLaunchingWithOptions
    /// and again after authorization completes to recover from long-term iOS delivery failures.
    func setupBackgroundDelivery() {
        // AppDelegate calls before restoreSettings; consult the durable switch.
        guard AppSettings.shared.healthEnabled, HKHealthStore.isHealthDataAvailable() else { return }

        // Tear down existing observers to prevent duplicate wake callbacks
        if !observerQueries.isEmpty {
            teardownObserverQueries()
            healthStore.disableAllBackgroundDelivery { success, error in
                if let error {
                    Self.logHealthFromBackground("disableAllBackgroundDelivery error: \(error.localizedDescription)")
                }
            }
        }

        // High-frequency metrics: already wake recall on every new sample
        // (heart rate / step writes) — these drive the regular telemetry beat.
        // Low-frequency metrics: weights, resting HR, body comp, temperatures,
        // workouts. Without observers these only got picked up on app launch
        // or as a piggyback on location/HR wake, which could leave a freshly
        // entered weight invisible until next foreground.
        let monitoredTypes: [HKQuantityTypeIdentifier] = [
            // High-frequency
            .stepCount,
            .heartRate,
            .heartRateVariabilitySDNN,
            .oxygenSaturation,
            // Low-frequency (added per Cdx audit; debounce coalesces bursts)
            .restingHeartRate,
            .respiratoryRate,
            .bodyMass,
            .bodyFatPercentage,
            .leanBodyMass,
            .bodyMassIndex,
            .bodyTemperature,
            .appleSleepingWristTemperature,
        ]

        for typeId in monitoredTypes {
            guard let sampleType = HKQuantityType.quantityType(forIdentifier: typeId) else { continue }

            // Enable background delivery — iOS wakes the app on new data
            healthStore.enableBackgroundDelivery(for: sampleType, frequency: .immediate) { success, error in
                if let error {
                    Self.logHealthFromBackground("BG delivery failed for \(typeId): \(error.localizedDescription)")
                }
            }

            // Observer query fires when new samples arrive
            let sampleTypeKey = sampleType.identifier
            let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { [weak self] _, completionHandler, error in
                // iOS treats `completionHandler()` as an ack; if it doesn't
                // come back within ~30s the system stops delivering. So we
                // ack immediately and run the actual send (debounced) later.
                completionHandler()
                guard error == nil else { return }
                Task { @MainActor [weak self] in
                    self?.observerWakeCounts[sampleTypeKey, default: 0] += 1
                    self?.scheduleDebouncedQueryAndSend()
                }
            }
            healthStore.execute(query)
            observerQueries.append(query)
        }

        // Sleep analysis — category type, handled separately from quantity types
        if let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            healthStore.enableBackgroundDelivery(for: sleepType, frequency: .immediate) { _, error in
                if let error {
                    Self.logHealthFromBackground("BG delivery failed for sleep: \(error.localizedDescription)")
                }
            }

            let sleepKey = sleepType.identifier
            let query = HKObserverQuery(sampleType: sleepType, predicate: nil) { [weak self] _, completionHandler, error in
                completionHandler()
                guard error == nil else { return }
                Task { @MainActor [weak self] in
                    self?.observerWakeCounts[sleepKey, default: 0] += 1
                    self?.scheduleDebouncedQueryAndSend()
                }
            }
            healthStore.execute(query)
            observerQueries.append(query)
        }

        // Workouts — low-frequency, but a fresh workout end is meaningful.
        let workoutType = HKWorkoutType.workoutType()
        healthStore.enableBackgroundDelivery(for: workoutType, frequency: .immediate) { _, error in
            if let error {
                Self.logHealthFromBackground("BG delivery failed for workout: \(error.localizedDescription)")
            }
        }
        let workoutKey = workoutType.identifier
        let workoutQuery = HKObserverQuery(sampleType: workoutType, predicate: nil) { [weak self] _, completionHandler, error in
            completionHandler()
            guard error == nil else { return }
            Task { @MainActor [weak self] in
                self?.observerWakeCounts[workoutKey, default: 0] += 1
                self?.scheduleDebouncedQueryAndSend()
            }
        }
        healthStore.execute(workoutQuery)
        observerQueries.append(workoutQuery)

        startObserverWakeLogger()

        ActivityLogger.shared.log(.health, "Background delivery registered for \(monitoredTypes.count + 2) types (incl. sleep + workout)")
    }

    /// Coalesce observer wakes inside `observerDebounceInterval`. If a recent
    /// queryAndSend happened, the next call is deferred until the window
    /// passes; further wakes inside the window collapse into the same task.
    private func scheduleDebouncedQueryAndSend() {
        guard isEnabled else { return }
        let elapsed = Date().timeIntervalSince(lastObserverSendAt)
        if elapsed >= observerDebounceInterval {
            // Outside the window — fire immediately.
            pendingObserverSendTask?.cancel()
            pendingObserverSendTask = nil
            lastObserverSendAt = Date()
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                await self.queryAndSend()
            }
            return
        }
        // Inside the debounce window — schedule (or replace) the deferred run.
        if pendingObserverSendTask != nil { return }
        let remaining = observerDebounceInterval - elapsed
        pendingObserverSendTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, remaining) * 1_000_000_000))
            guard let self else { return }
            self.pendingObserverSendTask = nil
            guard !Task.isCancelled, self.isEnabled else { return }
            self.lastObserverSendAt = Date()
            await self.queryAndSend()
        }
    }

    /// Fire hourly timer to log observer wake counts, then reset.
    /// Helps distinguish "observer firing but data missing" vs "observer never fires" (bg delivery dead).
    private func startObserverWakeLogger() {
        observerWakeLogTimer?.invalidate()
        observerWakeLogTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushObserverWakeLog()
            }
        }
    }

    private func flushObserverWakeLog() {
        guard !observerWakeCounts.isEmpty else {
            ActivityLogger.shared.log(.health, "Observer wakes (1h): none")
            return
        }
        let line = observerWakeCounts
            .sorted { $0.key < $1.key }
            .map { "\($0.key.shortHK)=\($0.value)" }
            .joined(separator: " ")
        ActivityLogger.shared.log(.health, "Observer wakes (1h): \(line)")
        observerWakeCounts.removeAll()
    }

    /// Stop observer queries (called on disable)
    private func teardownObserverQueries() {
        for query in observerQueries {
            healthStore.stop(query)
        }
        observerQueries.removeAll()
    }

    func disableBackgroundDelivery() {
        teardownObserverQueries()
        stopTimer()
        healthStore.disableAllBackgroundDelivery { success, error in
            if let error {
                Self.logHealthFromBackground("BG delivery disable failed: \(error.localizedDescription)")
            } else {
                Self.logHealthFromBackground("BG delivery disabled: \(success)")
            }
        }
    }

    // MARK: - Timer (supplementary — fires when no new HealthKit data triggers observer)

    func startTimer() {
        stopTimer()
        guard isEnabled else { return }
        timer = Timer.scheduledTimer(withTimeInterval: sendInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.queryAndSend()
            }
        }
        // Catch up once on unlock — queries are skipped while the device is locked.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                await self.queryAndSend()
            }
        }
    }

    func stopTimer() {
        timer?.invalidate()
        timer = nil
        pendingObserverSendTask?.cancel()
        pendingObserverSendTask = nil
        if let protectedDataObserver {
            NotificationCenter.default.removeObserver(protectedDataObserver)
            self.protectedDataObserver = nil
        }
    }

    // MARK: - Query and Send

    func queryAndSend() async {
        await queryAndSend(from: Date().addingTimeInterval(-sendInterval), to: Date())
    }

    func queryAndSendFull() async {
        let now = Date()
        await queryAndSend(from: now.addingTimeInterval(-24 * 3600), to: now)
    }

    private func queryAndSend(from start: Date, to end: Date) async {
        guard isEnabled else { return }
        guard !isQuerying else { return }
        isQuerying = true
        defer { isQuerying = false }

        // The HealthKit store is encrypted while the device is locked — every
        // query fails with "Protected health data is inaccessible". Skip, and
        // catch up once on unlock via `protectedDataObserver`.
        guard UIApplication.shared.isProtectedDataAvailable else {
            if !isSkippingForLock {
                isSkippingForLock = true
                ActivityLogger.shared.log(.health, "Skipped: device locked (protected data unavailable)")
            }
            return
        }
        isSkippingForLock = false

        await readAndSend(
            sync: { await self.syncRawSamples() },
            aggregate: { await self.aggregateHealthPayload(from: start, to: end) },
            send: { await self.sendSummary($0, from: start, to: end) }
        )
    }

    func readAndSend(
        sync: @MainActor () async -> Void,
        aggregate: @MainActor () async -> HealthPayload,
        send: @MainActor (HealthPayload) async -> Void
    ) async {
        await sync()
        guard isEnabled else { return }

        totalQueries += 1
        lastQueryAt = Date()
        lastSendResult = .sending

        let payload = await aggregate()
        // Switched off while the store was being read: no new send starts.
        guard isEnabled else {
            lastSendResult = .none
            return
        }

        await send(payload)
    }

    private func sendSummary(_ payload: HealthPayload, from start: Date, to end: Date) async {
        let isBackground = UIApplication.shared.applicationState != .active
        ActivityLogger.shared.log(.health, "Queried \(start.formatted(.dateTime.hour().minute()))–\(end.formatted(.dateTime.hour().minute())) [\(isBackground ? "bg" : "fg")] records=\(payload.records.count)")

        let hasAnyData = !payload.records.isEmpty
            || payload.sleep != nil
            || (payload.workouts?.isEmpty == false)
            || payload.sleepSessions != nil
            || payload.heartRateDays != nil
        if !hasAnyData {
            ActivityLogger.shared.log(.health, "Skipped: auth=\(isAuthorized) records=0")
            lastSendResult = .error("all metrics nil")
            return
        }

        let fingerprint = Self.fingerprint(payload)
        if fingerprint == lastPostedFingerprint,
           let postedAt = lastPostedAt,
           Date().timeIntervalSince(postedAt) < Self.unchangedKeepaliveInterval {
            ActivityLogger.shared.log(.health, "Unchanged since last POST — not sent")
            return
        }

        if isBackground {
            // In background, use TelemetryUploader with beginBackgroundTask for reliable delivery
            registerPendingHealthFingerprint(deliveryID: payload.deliveryID.uuidString, fingerprint: fingerprint)
            let outcome = await TelemetryUploader.shared.uploadHealthOnly(payload)
            switch outcome {
            case .acknowledged(_, let source):
                acknowledgeBackgroundHealth(deliveryID: payload.deliveryID.uuidString,
                                            fingerprint: fingerprint, source: source)
                ActivityLogger.shared.log(.health, "Background Health acknowledged: \(payload.recordsLogSummary())")
            case .scheduled:
                lastSendResult = .sending
                ActivityLogger.shared.log(.health, "Background Health scheduled; awaiting acknowledgement")
            case .failed(_, let detail):
                pendingBackgroundHealthFingerprints.removeValue(forKey: payload.deliveryID.uuidString)
                lastSendResult = .error(detail)
                totalSendErrors += 1
                recordHealthError(detail)
                ActivityLogger.shared.log(.health, "Error: \(detail)")
            }
        } else {
            registerPendingHealthFingerprint(deliveryID: payload.deliveryID.uuidString, fingerprint: fingerprint)
            let result = await TelemetryService.shared.sendHealth(payload)
            lastSendResult = result
            if case .sent = result {
                let firstAcknowledgement = acknowledgedBackgroundHealthIDs.insert(payload.deliveryID.uuidString).inserted
                pendingBackgroundHealthFingerprints.removeValue(forKey: payload.deliveryID.uuidString)
                acknowledgedBackgroundHealthFingerprints[payload.deliveryID.uuidString] = fingerprint
                let now = Date()
                lastSentTime = now
                lastAcceptedAt = now
                lastPostedFingerprint = fingerprint
                lastPostedAt = now
                if firstAcknowledgement { totalSuccessfulSends += 1 }
                lastErrorAt = nil
                lastErrorMessage = nil
                ActivityLogger.shared.log(.health, "Sent: \(payload.recordsLogSummary())")
            } else if case .error(let detail) = result {
                totalSendErrors += 1
                recordHealthError(detail)
                ActivityLogger.shared.log(.health, "Error: \(detail)")
            } else if case .sending = result {
                ActivityLogger.shared.log(.health, "Health acknowledgement pending")
            }
        }
    }

    func resetRuntimeCounters() {
        totalQueries = 0
        totalSuccessfulSends = 0
        totalSendErrors = 0
        totalAuthorizationFailures = 0
        lastQueryAt = nil
        lastErrorAt = nil
        lastErrorMessage = nil
        suppressedDuplicateErrors = 0
        errorHistory.removeAll()
        acknowledgedBackgroundHealthIDs.removeAll()
        acknowledgedBackgroundHealthFingerprints.removeAll()
        pendingBackgroundHealthFingerprints.removeAll()
        lastSendResult = .none
    }

    /// Completes a previously scheduled background Health delivery. The
    /// fingerprint is read from the durable batch row, never from a fresh
    /// HealthKit query, so a callback cannot acknowledge the wrong snapshot.
    func registerPendingHealthFingerprint(deliveryID: String, fingerprint: String) {
        guard !deliveryID.isEmpty, !fingerprint.isEmpty else { return }
        pendingBackgroundHealthFingerprints[deliveryID] = fingerprint
    }

    @discardableResult
    func acknowledgeBackgroundHealth(deliveryID: String, fingerprint: String,
                                     source: HealthUploadSource) -> Bool {
        guard !deliveryID.isEmpty, !fingerprint.isEmpty else { return false }
        if let acknowledgedFingerprint = acknowledgedBackgroundHealthFingerprints[deliveryID] {
            return acknowledgedFingerprint == fingerprint
        }
        // A relaunch restores this binding from the authenticated durable ledger,
        // not a fresh Health query. Reject conflicts when a live binding exists.
        guard pendingBackgroundHealthFingerprints[deliveryID].map({ $0 == fingerprint }) ?? true else { return false }
        pendingBackgroundHealthFingerprints.removeValue(forKey: deliveryID)
        acknowledgedBackgroundHealthFingerprints[deliveryID] = fingerprint
        guard acknowledgedBackgroundHealthIDs.insert(deliveryID).inserted else { return true }
        let now = Date()
        lastSentTime = now
        lastAcceptedAt = now
        lastPostedFingerprint = fingerprint
        lastPostedAt = now
        totalSuccessfulSends += 1
        lastErrorAt = nil
        lastErrorMessage = nil
        lastSendResult = .sent(status: 0, body: "bg-acknowledged-\(source.rawValue)")
        ActivityLogger.shared.log(.health, "Background Health acknowledged: deliveryID=\(deliveryID)")
        return true
    }

    // MARK: - Data Aggregation

    /// Returns the self-describing `HealthPayload` (records + sleep + workouts
    /// with measurement time + provenance per metric).
    /// Content identity of a payload. Excludes fields that move on every query
    /// (`collectedAt`, aggregation interval end) so an unchanged snapshot is
    /// recognized as a duplicate and not re-POSTed.
    nonisolated static func fingerprint(_ payload: HealthPayload) -> String {
        var parts: [String] = payload.records.map { r in
            let measuredAt = r.aggregation == "latest" ? "\(r.measuredAt.timeIntervalSince1970)" : ""
            return [
                r.metricId,
                r.value.map { "\($0)" } ?? "",
                r.valueText ?? "",
                r.valueMin.map { "\($0)" } ?? "",
                r.valueMax.map { "\($0)" } ?? "",
                measuredAt,
                r.sourceBundleId ?? "",
                r.sourceObservationID ?? "",
                r.sourceDeviceID ?? "",
            ].joined(separator: "|")
        }
        if let sleep = payload.sleep {
            let lastEnd = sleep.segments?.last?.end.timeIntervalSince1970 ?? 0
            parts.append("sleep|\(sleep.total ?? -1)|\(sleep.segments?.count ?? 0)|\(lastEnd)")
        }
        for interval in payload.sleepTimeline ?? [] {
            parts.append("sleepInterval|\(interval.start.timeIntervalSince1970)|\(interval.end.timeIntervalSince1970)|\(interval.stage)|\(interval.source)|\(interval.sourceDeviceID ?? "")|\(interval.conflicting)")
        }
        for w in payload.workouts ?? [] {
            parts.append("workout|\(w.activityType)|\(w.start.timeIntervalSince1970)|\(w.end.timeIntervalSince1970)")
        }
        for session in payload.sleepSessions ?? [] {
            parts.append("session|\(session.start.timeIntervalSince1970)|\(session.end.timeIntervalSince1970)|\(session.totalMinutes)|\(session.sourceBundleId ?? "")")
        }
        for day in payload.heartRateDays ?? [] {
            parts.append("hrday|\(day.day)|\(day.avg)|\(day.min)|\(day.max)")
        }
        return parts.joined(separator: "\n")
    }

    func aggregateHealthPayload(from start: Date, to end: Date) async -> HealthPayload {
        // Per-metric query windows
        // - Cumulative / discrete avg / discrete stats: bounded windows so the
        //   aggregation reflects "today" or "last 24h".
        // - Latest samples: window widened to Date.distantPast so we never drop
        //   a low-frequency measurement (body weight measured weeks ago is still
        //   valid; server uses `measuredAt` to decide how to use it).
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: end)
        let twentyFourHoursAgo = end.addingTimeInterval(-24 * 3600)
        let latestLookback = Date.distantPast

        // Cumulative daily totals — today 00:00 to now
        async let stepsResult = queryCumulativeSum(.stepCount, unit: .count(), from: todayStart, to: end)
        async let energyResult = queryCumulativeSum(.activeEnergyBurned, unit: .kilocalorie(), from: todayStart, to: end)
        async let basalEnergyResult = queryCumulativeSum(.basalEnergyBurned, unit: .kilocalorie(), from: todayStart, to: end)
        async let distanceResult = queryCumulativeSum(.distanceWalkingRunning, unit: .meter(), from: todayStart, to: end)
        async let flightsResult = queryCumulativeSum(.flightsClimbed, unit: .count(), from: todayStart, to: end)
        // Heart rate — 24h window (smart rings batch-sync, may write hours after measurement)
        async let heartRateResult = queryDiscreteStats(.heartRate, unit: HKUnit.count().unitDivided(by: .minute()), from: twentyFourHoursAgo, to: end)
        // Vitals — discrete averages stay on 24h. Latest samples use distantPast
        // so old values still come through with their measuredAt.
        async let restingHRResult = queryLatestSample(.restingHeartRate, unit: HKUnit.count().unitDivided(by: .minute()), from: latestLookback, to: end)
        async let hrvResult = queryDiscreteAvg(.heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), from: twentyFourHoursAgo, to: end)
        async let oxygenResult = queryLatestSample(.oxygenSaturation, unit: .percent(), from: latestLookback, to: end)
        async let respiratoryResult = queryDiscreteAvg(.respiratoryRate, unit: HKUnit.count().unitDivided(by: .minute()), from: twentyFourHoursAgo, to: end)
        // Body metrics — distantPast so monthly weigh-ins / occasional body comp
        // measurements are not silently discarded.
        async let bodyMassResult = queryLatestSample(.bodyMass, unit: .gramUnit(with: .kilo), from: latestLookback, to: end)
        async let bodyFatResult = queryLatestSample(.bodyFatPercentage, unit: .percent(), from: latestLookback, to: end)
        async let leanBodyMassResult = queryLatestSample(.leanBodyMass, unit: .gramUnit(with: .kilo), from: latestLookback, to: end)
        async let bmiResult = queryLatestSample(.bodyMassIndex, unit: .count(), from: latestLookback, to: end)
        async let bodyTempResult = queryLatestSample(.bodyTemperature, unit: .degreeCelsius(), from: latestLookback, to: end)
        async let wristTempResult = queryLatestSample(.appleSleepingWristTemperature, unit: .degreeCelsius(), from: latestLookback, to: end)
        // Sleep — look back 24 hours to capture full sleep sessions.
        // Smart rings may write sleep samples with early startDates (naps, early bedtime).
        let sleepLookback = twentyFourHoursAgo
        async let sleepResult = querySleep(from: sleepLookback, to: end)
        async let workoutsResult = queryWorkouts(from: todayStart, to: end)
        // History — a source may write days after measuring (docs/healthkit.md), so these
        // are rebuilt from the store each time rather than read from a recent window.
        let historyStart = calendar.date(byAdding: .day, value: -Self.historyDays, to: todayStart) ?? todayStart
        async let sleepSessionsResult = querySleepSessions(from: historyStart, to: end)
        async let heartRateDaysResult = queryHeartRateDays(from: historyStart, to: end, calendar: calendar)

        // Resolve all query results once.
        let steps = await stepsResult
        let energy = await energyResult
        let basalEnergy = await basalEnergyResult
        let distance = await distanceResult
        let flights = await flightsResult
        let heartRate = await heartRateResult
        let restingHR = await restingHRResult
        let hrv = await hrvResult
        let oxygen = await oxygenResult
        let respiratory = await respiratoryResult
        let bodyMass = await bodyMassResult
        let bodyFat = await bodyFatResult
        let leanBodyMass = await leanBodyMassResult
        let bmi = await bmiResult
        let bodyTemp = await bodyTempResult
        let wristTemp = await wristTempResult
        let sleep = await sleepResult
        let workouts = await workoutsResult
        let historySleep = await sleepSessionsResult
        let sleepSessions = historySleep.sessions
        let heartRateDays = await heartRateDaysResult

        // --- Build self-describing HealthPayload ---
        var records: [HealthRecord] = []

        func appendCumulative(_ id: HKQuantityTypeIdentifier, _ result: CumulativeSumResult?, unit: String) {
            guard let r = result else { return }
            records.append(HealthRecord(
                metricId: id.rawValue,
                value: r.value,
                valueText: nil,
                valueMin: nil, valueMax: nil,
                unit: unit,
                aggregation: "cumulativeSum",
                measuredAt: r.intervalEnd,
                intervalStart: r.intervalStart,
                intervalEnd: r.intervalEnd,
                sampleCount: r.sampleCount,
                source: r.source,
                sourceBundleId: r.sourceBundleId,
                deviceModel: r.deviceModel
            ))
        }
        func appendLatest(_ id: HKQuantityTypeIdentifier, _ result: LatestSampleResult?, unit: String, scaleToPercent: Bool = false) {
            guard let r = result else { return }
            let v = scaleToPercent ? r.value * 100 : r.value
            records.append(HealthRecord(
                metricId: id.rawValue,
                value: v,
                valueText: nil,
                valueMin: nil, valueMax: nil,
                unit: unit,
                aggregation: "latest",
                measuredAt: r.measuredAt,
                intervalStart: nil, intervalEnd: nil,
                sampleCount: nil,
                source: r.source,
                sourceBundleId: r.sourceBundleId,
                deviceModel: r.deviceModel
            ))
        }
        func appendAvg(_ id: HKQuantityTypeIdentifier, _ result: DiscreteAvgResult?, unit: String) {
            guard let r = result else { return }
            records.append(HealthRecord(
                metricId: id.rawValue,
                value: r.avg,
                valueText: nil,
                valueMin: nil, valueMax: nil,
                unit: unit,
                aggregation: "discreteAvg",
                measuredAt: r.intervalEnd,
                intervalStart: r.intervalStart,
                intervalEnd: r.intervalEnd,
                sampleCount: r.sampleCount,
                source: r.source,
                sourceBundleId: r.sourceBundleId,
                deviceModel: r.deviceModel
            ))
        }
        func appendStats(_ id: HKQuantityTypeIdentifier, _ result: DiscreteStatsResult?, unit: String) {
            guard let r = result else { return }
            records.append(HealthRecord(
                metricId: id.rawValue,
                value: r.avg,
                valueText: nil,
                valueMin: r.min, valueMax: r.max,
                unit: unit,
                aggregation: "discreteStats",
                measuredAt: r.intervalEnd,
                intervalStart: r.intervalStart,
                intervalEnd: r.intervalEnd,
                sampleCount: r.sampleCount,
                source: r.source,
                sourceBundleId: r.sourceBundleId,
                deviceModel: r.deviceModel
            ))
        }

        appendCumulative(.stepCount, steps, unit: "count")
        appendCumulative(.activeEnergyBurned, energy, unit: "kcal")
        appendCumulative(.basalEnergyBurned, basalEnergy, unit: "kcal")
        appendCumulative(.distanceWalkingRunning, distance, unit: "m")
        appendCumulative(.flightsClimbed, flights, unit: "count")

        appendStats(.heartRate, heartRate, unit: "count/min")
        appendLatest(.restingHeartRate, restingHR, unit: "count/min")
        appendAvg(.heartRateVariabilitySDNN, hrv, unit: "ms")
        appendLatest(.oxygenSaturation, oxygen, unit: "%", scaleToPercent: true)
        appendAvg(.respiratoryRate, respiratory, unit: "count/min")

        appendLatest(.bodyMass, bodyMass, unit: "kg")
        appendLatest(.bodyFatPercentage, bodyFat, unit: "%", scaleToPercent: true)
        appendLatest(.leanBodyMass, leanBodyMass, unit: "kg")
        appendLatest(.bodyMassIndex, bmi, unit: "count")
        appendLatest(.bodyTemperature, bodyTemp, unit: "degC")
        appendLatest(.appleSleepingWristTemperature, wristTemp, unit: "degC")

        let healthKit = HealthPayload(
            collectedAt: end,
            records: records,
            sleep: sleep,
            workouts: workouts,
            sleepSessions: sleepSessions.isEmpty ? nil : sleepSessions,
            heartRateDays: heartRateDays.isEmpty ? nil : heartRateDays
        )
        latestHealthKitPayload = healthKit
        latestHealthKitPayload?.healthKitSleepTimeline = historySleep.segments
        var combined = HealthDataIntegrator.combine(healthKit: latestHealthKitPayload,
            ring: SmartRingManager.shared.isEnabled ? SmartRingManager.shared.healthSamples : [],
            collectedAt: end, deviceModelID: AppSettings.shared.smartRingDeviceModelID)
        if SmartRingManager.shared.isEnabled {
            combined.nativeFatigueEstimate = SmartRingManager.shared.fatigueSnapshot
            combined.stressEstimate = SmartRingManager.shared.stressSnapshot
        }
        return combined
    }

    // MARK: - Query Helpers

    // MARK: - Intermediate result types (carry timestamp + provenance)
    //
    // Each query helper returns one of these so the aggregator can build a
    // `HealthRecord` per metric with measurement time + source/device info.

    struct LatestSampleResult {
        let value: Double
        let measuredAt: Date
        let source: String?
        let sourceBundleId: String?
        let deviceModel: String?
    }

    struct CumulativeSumResult {
        let value: Double
        let intervalStart: Date
        let intervalEnd: Date
        /// Optional — provenance is "representative latest sample" only,
        /// taken via limit=1 query to avoid scanning thousands of samples
        /// per HR/HRV background wake. nil when not retrieved.
        let sampleCount: Int?
        let source: String?
        let sourceBundleId: String?
        let deviceModel: String?
    }

    struct DiscreteAvgResult {
        let avg: Double
        let intervalStart: Date
        let intervalEnd: Date
        let sampleCount: Int?
        let source: String?
        let sourceBundleId: String?
        let deviceModel: String?
    }

    struct DiscreteStatsResult {
        let avg: Double
        let min: Double
        let max: Double
        let intervalStart: Date
        let intervalEnd: Date
        let sampleCount: Int?
        let source: String?
        let sourceBundleId: String?
        let deviceModel: String?
    }

    private func queryCumulativeSum(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        from start: Date,
        to end: Date
    ) async -> CumulativeSumResult? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            Self.logHK("\(identifier.rawValue.shortHK): type-unavailable")
            return nil
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)

        let stats: HKStatistics? = await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, stats, error in
                if let error {
                    Self.logHK("\(identifier.rawValue.shortHK): err(\(error.localizedDescription))")
                }
                continuation.resume(returning: stats)
            }
            healthStore.execute(query)
        }

        guard let stats, let value = stats.sumQuantity()?.doubleValue(for: unit) else {
            return nil
        }

        // Resolve source/device + sample count via a quick contributing-samples scan.
        let provenance = await fetchProvenance(type: type, predicate: predicate)
        Self.logHK("\(identifier.rawValue.shortHK): \(String(format: "%.1f", value)) src=\(provenance.source ?? "n/a")")
        return CumulativeSumResult(
            value: value,
            intervalStart: start,
            intervalEnd: end,
            sampleCount: provenance.sampleCount,
            source: provenance.source,
            sourceBundleId: provenance.sourceBundleId,
            deviceModel: provenance.deviceModel
        )
    }

    private func queryDiscreteStats(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        from start: Date,
        to end: Date
    ) async -> DiscreteStatsResult? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            Self.logHK("\(identifier.rawValue.shortHK): type-unavailable")
            return nil
        }
        // .strictEndDate: smart ring samples may have startDate before the window
        // but endDate inside the window (batched overnight syncs).
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)

        let stats: HKStatistics? = await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.discreteAverage, .discreteMin, .discreteMax]
            ) { _, stats, error in
                if let error {
                    Self.logHK("\(identifier.rawValue.shortHK): err(\(error.localizedDescription))")
                }
                continuation.resume(returning: stats)
            }
            healthStore.execute(query)
        }

        guard let stats,
              let avg = stats.averageQuantity()?.doubleValue(for: unit),
              let mn = stats.minimumQuantity()?.doubleValue(for: unit),
              let mx = stats.maximumQuantity()?.doubleValue(for: unit) else {
            return nil
        }

        let provenance = await fetchProvenance(type: type, predicate: predicate)
        Self.logHK("\(identifier.rawValue.shortHK): avg=\(String(format: "%.1f", avg)) min=\(String(format: "%.1f", mn)) max=\(String(format: "%.1f", mx)) src=\(provenance.source ?? "n/a")")
        return DiscreteStatsResult(
            avg: avg, min: mn, max: mx,
            intervalStart: start,
            intervalEnd: end,
            sampleCount: provenance.sampleCount,
            source: provenance.source,
            sourceBundleId: provenance.sourceBundleId,
            deviceModel: provenance.deviceModel
        )
    }

    private func queryDiscreteAvg(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        from start: Date,
        to end: Date
    ) async -> DiscreteAvgResult? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            Self.logHK("\(identifier.rawValue.shortHK): type-unavailable")
            return nil
        }
        // .strictEndDate for smart ring batch-sync samples
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)

        let stats: HKStatistics? = await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .discreteAverage
            ) { _, stats, error in
                if let error {
                    Self.logHK("\(identifier.rawValue.shortHK): err(\(error.localizedDescription))")
                }
                continuation.resume(returning: stats)
            }
            healthStore.execute(query)
        }

        guard let stats, let value = stats.averageQuantity()?.doubleValue(for: unit) else {
            return nil
        }

        let provenance = await fetchProvenance(type: type, predicate: predicate)
        Self.logHK("\(identifier.rawValue.shortHK): avg=\(String(format: "%.1f", value)) src=\(provenance.source ?? "n/a")")
        return DiscreteAvgResult(
            avg: value,
            intervalStart: start,
            intervalEnd: end,
            sampleCount: provenance.sampleCount,
            source: provenance.source,
            sourceBundleId: provenance.sourceBundleId,
            deviceModel: provenance.deviceModel
        )
    }

    private func queryLatestSample(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        from start: Date,
        to end: Date
    ) async -> LatestSampleResult? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            Self.logHK("\(identifier.rawValue.shortHK): type-unavailable")
            return nil
        }
        // .strictEndDate for smart ring batch-sync samples
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)
        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: 1,
                sortDescriptors: [sortDescriptor]
            ) { _, samples, error in
                guard let sample = samples?.first as? HKQuantitySample else {
                    if let error {
                        Self.logHK("\(identifier.rawValue.shortHK): err(\(error.localizedDescription))")
                    }
                    continuation.resume(returning: nil)
                    return
                }
                let value = sample.quantity.doubleValue(for: unit)
                let result = LatestSampleResult(
                    value: value,
                    measuredAt: sample.endDate,
                    source: sample.sourceRevision.source.name,
                    sourceBundleId: sample.sourceRevision.source.bundleIdentifier,
                    deviceModel: sample.device?.model
                )
                Self.logHK("\(identifier.rawValue.shortHK): \(String(format: "%.2f", value)) at=\(sample.endDate.formatted(.iso8601)) src=\(sample.sourceRevision.source.name)")
                continuation.resume(returning: result)
            }
            healthStore.execute(query)
        }
    }

    private struct ProvenanceInfo {
        /// Always nil from this lightweight path (limit=1 cannot count). Reserved
        /// for a future opt-in pass on a small allowlist of metrics.
        let sampleCount: Int?
        let source: String?
        let sourceBundleId: String?
        let deviceModel: String?
    }

    /// Lightweight provenance lookup for aggregate statistics. Reads only the
    /// most recent contributing sample (limit=1, sorted by endDate desc) to
    /// surface a *representative* source/device. Avoids the original
    /// `HKObjectQueryNoLimit` scan that would pull thousands of HR samples
    /// during a background wake.
    ///
    /// Caveats (per Cdx audit):
    /// - This is a "representative" source, not a full breakdown. Aggregates
    ///   that span multiple sources (e.g. steps from iPhone + Apple Watch +
    ///   third-party app) will only reflect the latest writer.
    /// - `sampleCount` is intentionally nil here. Server should treat
    ///   aggregate provenance as best-effort, and use `sleep.segments` /
    ///   `workouts[]` / latest records for stable routing.
    private func fetchProvenance(
        type: HKQuantityType,
        predicate: NSPredicate
    ) async -> ProvenanceInfo {
        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: 1,
                sortDescriptors: [sortDescriptor]
            ) { _, samples, _ in
                let latest = (samples?.first as? HKQuantitySample)
                continuation.resume(returning: ProvenanceInfo(
                    sampleCount: nil,
                    source: latest?.sourceRevision.source.name,
                    sourceBundleId: latest?.sourceRevision.source.bundleIdentifier,
                    deviceModel: latest?.device?.model
                ))
            }
            healthStore.execute(query)
        }
    }

    private func querySleep(from start: Date, to end: Date) async -> SleepSummary? {
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        // Use .strictEndDate to capture sleep sessions that END within the window.
        // Smart rings may write sleep samples with startDate before the 14h lookback
        // (e.g. early evening nap at 18:00), and .strictStartDate would miss them.
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)
        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: sleepType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sortDescriptor]
            ) { _, samples, error in
                guard let samples = samples as? [HKCategorySample], !samples.isEmpty else {
                    if let error {
                        Self.logHK("sleep: err(\(error.localizedDescription))")
                    }
                    continuation.resume(returning: nil)
                    return
                }

                var summary = SleepSummary()
                var totalMinutes: Double = 0
                var segments: [SleepSegment] = []

                for sample in samples {
                    let minutes = sample.endDate.timeIntervalSince(sample.startDate) / 60.0

                    let stageName: String?
                    switch sample.value {
                    case HKCategoryValueSleepAnalysis.asleepREM.rawValue:
                        summary.rem = (summary.rem ?? 0) + minutes
                        totalMinutes += minutes
                        stageName = "asleepREM"
                    case HKCategoryValueSleepAnalysis.asleepDeep.rawValue:
                        summary.deep = (summary.deep ?? 0) + minutes
                        totalMinutes += minutes
                        stageName = "asleepDeep"
                    case HKCategoryValueSleepAnalysis.asleepCore.rawValue:
                        summary.core = (summary.core ?? 0) + minutes
                        totalMinutes += minutes
                        stageName = "asleepCore"
                    case HKCategoryValueSleepAnalysis.awake.rawValue:
                        summary.awake = (summary.awake ?? 0) + minutes
                        stageName = "awake"
                    case HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue:
                        totalMinutes += minutes
                        stageName = "asleepUnspecified"
                    case HKCategoryValueSleepAnalysis.inBed.rawValue:
                        stageName = "inBed"
                    default:
                        stageName = nil
                    }

                    if let stageName {
                        segments.append(SleepSegment(
                            start: sample.startDate,
                            end: sample.endDate,
                            stage: stageName,
                            source: sample.sourceRevision.source.name,
                            sourceBundleId: sample.sourceRevision.source.bundleIdentifier,
                            deviceModel: sample.device?.model
                        ))
                    }
                }

                summary.total = totalMinutes
                summary.segments = segments.isEmpty ? nil : segments
                Self.logHK("sleep: total=\(String(format: "%.0f", totalMinutes))m deep=\(Int(summary.deep ?? 0)) rem=\(Int(summary.rem ?? 0)) core=\(Int(summary.core ?? 0)) awake=\(Int(summary.awake ?? 0)) segments=\(segments.count) n=\(samples.count)")
                continuation.resume(returning: summary)
            }
            healthStore.execute(query)
        }
    }

    // MARK: - Raw samples

    /// Sends every sample written since the last pass, in the order HealthKit saved them,
    /// including late batches and deletions (docs/healthkit.md). A type's anchor moves only
    /// after the outbox holds the batch. Samples measured before `rawSamplesFloor` wait
    /// for the owner's Hub retention decision.
    private func syncRawSamples() async {
        guard !isSyncingRawSamples, HubDeliveryService.shared.isEnabled(.healthSamples) else { return }
        isSyncingRawSamples = true
        defer { isSyncingRawSamples = false }
        let defaults = UserDefaults.standard
        let floorKey = "hub.healthSamples.floor.v1"
        let floor: Date
        if let stored = defaults.object(forKey: floorKey) as? Date {
            floor = stored
        } else {
            floor = Date().addingTimeInterval(-TimeInterval(Self.historyDays) * 86400)
            defaults.set(floor, forKey: floorKey)
        }
        let ledgerURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("health-sample-ledger.json")
        var ledger = (try? Data(contentsOf: ledgerURL)).flatMap { try? JSONDecoder().decode(HealthSampleLedger.self, from: $0) }
            ?? HealthSampleLedger()
        ledger.prune(before: Date().addingTimeInterval(-40 * 86400))
        var sent = 0
        var withheld = 0
        for type in readTypes.compactMap({ $0 as? HKSampleType }).sorted(by: { $0.identifier < $1.identifier }) {
            let key = "hub.healthSamples.anchor.v2.\(type.identifier)"
            var anchor = defaults.data(forKey: key).flatMap {
                try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
            }
            while isEnabled {
                guard let page = await queryRawPage(type: type, floor: floor, anchor: anchor) else { break }
                // Switched off meanwhile: this page is not recorded as read, so it comes again
                // once Health is back on.
                guard isEnabled else { return }
                var next = ledger
                let news = next.news(items: page.items, deleted: page.deleted)
                let encoded = news.items.compactMap { try? HubRawEvent.encoder.encode($0) }
                if !encoded.isEmpty || !news.deleted.isEmpty {
                    do {
                        try await HubRawEvent.admit(route: .healthSamples, items: encoded,
                                                    deleted: news.deleted, occurredAt: Date())
                    } catch {
                        Self.logHK("rawSamples \(type.identifier.shortHK): admission refused")
                        return
                    }
                }
                ledger = next
                if page.count > 0, let data = try? JSONEncoder().encode(ledger) {
                    try? data.write(to: ledgerURL, options: .atomic)
                }
                anchor = page.anchor
                if let anchor, let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) {
                    defaults.set(data, forKey: key)
                }
                sent += news.items.count + news.deleted.count
                withheld += page.count - news.items.count - news.deleted.count
                if page.count < HubRawStream.maxItemsPerEvent { break }
            }
        }
        if sent + withheld > 0 { Self.logHK("rawSamples: admitted \(sent), no news \(withheld)") }
    }

    private struct RawPage {
        let items: [RawHealthSample]
        let deleted: [String]
        let anchor: HKQueryAnchor?
        let count: Int
    }

    private func queryRawPage(type: HKSampleType, floor: Date, anchor: HKQueryAnchor?) async -> RawPage? {
        let predicate = HKQuery.predicateForSamples(withStart: floor, end: nil, options: [])
        return await withCheckedContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type, predicate: predicate, anchor: anchor,
                limit: HubRawStream.maxItemsPerEvent
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    Self.logHK("rawSamples \(type.identifier.shortHK): err(\(error.localizedDescription))")
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: RawPage(
                    items: (samples ?? []).map(Self.rawSample),
                    deleted: (deleted ?? []).map(\.uuid.uuidString),
                    anchor: newAnchor,
                    count: (samples?.count ?? 0) + (deleted?.count ?? 0)
                ))
            }
            healthStore.execute(query)
        }
    }

    private nonisolated static func rawSample(_ sample: HKSample) -> RawHealthSample {
        var value: Double?
        var unit: String?
        var text: String?
        var duration: Double?
        if let quantity = sample as? HKQuantitySample, let hkUnit = rawUnit(quantity.quantityType) {
            value = quantity.quantity.doubleValue(for: hkUnit)
            unit = hkUnit.unitString
        } else if let category = sample as? HKCategorySample {
            value = Double(category.value)
            text = sleepStageName(category.value)
        } else if let workout = sample as? HKWorkout {
            text = workoutActivityName(workout.workoutActivityType)
            duration = workout.duration
        }
        return RawHealthSample(
            uuid: sample.uuid.uuidString, type: sample.sampleType.identifier,
            start: sample.startDate, end: sample.endDate,
            value: value, unit: unit, valueText: text,
            source: sample.sourceRevision.source.name,
            sourceBundleId: sample.sourceRevision.source.bundleIdentifier,
            sourceVersion: sample.sourceRevision.version,
            deviceModel: sample.device?.model,
            durationSeconds: duration
        )
    }

    private nonisolated static func rawUnit(_ type: HKQuantityType) -> HKUnit? {
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        let candidates: [HKUnit] = [.count(), perMinute, .secondUnit(with: .milli), .kilocalorie(),
                                    .meter(), .percent(), .gramUnit(with: .kilo), .degreeCelsius()]
        return candidates.first { type.is(compatibleWith: $0) }
    }

    private func querySleepSessions(from start: Date, to end: Date) async -> (sessions: [SleepSession], segments: [SleepSegment]) {
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return ([], []) }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)
        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: sleepType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    Self.logHK("sleepSessions: err(\(error.localizedDescription))")
                }
                let inputs: [SleepSampleInput] = (samples as? [HKCategorySample] ?? []).compactMap { sample in
                    guard let stage = Self.sleepStageName(sample.value) else { return nil }
                    return SleepSampleInput(
                        start: sample.startDate,
                        end: sample.endDate,
                        stage: stage,
                        source: sample.sourceRevision.source.name,
                        sourceBundleId: sample.sourceRevision.source.bundleIdentifier
                    )
                }
                let sessions = SleepSessionBuilder.sessions(from: inputs)
                if let last = sessions.last {
                    Self.logHK("sleepSessions: n=\(sessions.count) samples=\(inputs.count) lastEnd=\(last.end.ISO8601Format()) lastTotal=\(Int(last.totalMinutes))m")
                }
                let segments = inputs.map { SleepSegment(start: $0.start, end: $0.end, stage: $0.stage,
                    source: $0.source, sourceBundleId: $0.sourceBundleId, deviceModel: nil) }
                continuation.resume(returning: (sessions, segments))
            }
            healthStore.execute(query)
        }
    }

    private nonisolated static func sleepStageName(_ value: Int) -> String? {
        switch value {
        case HKCategoryValueSleepAnalysis.asleepREM.rawValue: return "asleepREM"
        case HKCategoryValueSleepAnalysis.asleepDeep.rawValue: return "asleepDeep"
        case HKCategoryValueSleepAnalysis.asleepCore.rawValue: return "asleepCore"
        case HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue: return "asleepUnspecified"
        case HKCategoryValueSleepAnalysis.awake.rawValue: return "awake"
        case HKCategoryValueSleepAnalysis.inBed.rawValue: return "inBed"
        default: return nil
        }
    }

    private func queryHeartRateDays(from start: Date, to end: Date, calendar: Calendar) async -> [HeartRateDay] {
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return [] }
        let unit = HKUnit.count().unitDivided(by: .minute())
        let timeZone = calendar.timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        return await withCheckedContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.discreteAverage, .discreteMin, .discreteMax],
                anchorDate: start,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    Self.logHK("heartRateDays: err(\(error.localizedDescription))")
                }
                var days: [HeartRateDay] = []
                collection?.enumerateStatistics(from: start, to: end) { stats, _ in
                    guard let avg = stats.averageQuantity()?.doubleValue(for: unit),
                          let low = stats.minimumQuantity()?.doubleValue(for: unit),
                          let high = stats.maximumQuantity()?.doubleValue(for: unit) else { return }
                    days.append(HeartRateDay(
                        day: formatter.string(from: stats.startDate),
                        timeZone: timeZone.identifier,
                        avg: avg, min: low, max: high
                    ))
                }
                if let last = days.last {
                    Self.logHK("heartRateDays: n=\(days.count) last=\(last.day)")
                }
                continuation.resume(returning: days)
            }
            healthStore.execute(query)
        }
    }

    private func queryWorkouts(from start: Date, to end: Date) async -> [WorkoutSummary]? {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let sortDescriptor = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: HKWorkoutType.workoutType(),
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sortDescriptor]
            ) { _, samples, _ in
                guard let workouts = samples as? [HKWorkout], !workouts.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }

                let summaries = workouts.map { workout in
                    WorkoutSummary(
                        activityType: Self.workoutActivityName(workout.workoutActivityType),
                        durationSeconds: workout.duration,
                        energyKcal: workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()),
                        distanceMeters: workout.totalDistance?.doubleValue(for: .meter()),
                        start: workout.startDate,
                        end: workout.endDate,
                        source: workout.sourceRevision.source.name,
                        sourceBundleId: workout.sourceRevision.source.bundleIdentifier,
                        deviceModel: workout.device?.model
                    )
                }

                continuation.resume(returning: summaries)
            }
            healthStore.execute(query)
        }
    }

    private nonisolated static func workoutActivityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "running"
        case .walking: return "walking"
        case .cycling: return "cycling"
        case .swimming: return "swimming"
        case .yoga: return "yoga"
        case .functionalStrengthTraining: return "strength_training"
        case .traditionalStrengthTraining: return "strength_training"
        case .highIntensityIntervalTraining: return "hiit"
        case .elliptical: return "elliptical"
        case .rowing: return "rowing"
        case .stairClimbing: return "stair_climbing"
        case .hiking: return "hiking"
        case .dance: return "dance"
        case .cooldown: return "cooldown"
        case .coreTraining: return "core_training"
        case .pilates: return "pilates"
        case .mixedCardio: return "mixed_cardio"
        default: return "other"
        }
    }
}

private extension HealthKitManager {
    /// Nonisolated log helper — safe to call from HKSampleQuery/HKStatisticsQuery
    /// completion handlers which run on background queues.
    nonisolated static func logHK(_ message: String) {
        logHealthFromBackground("HK " + message)
    }

    nonisolated static func logHealthFromBackground(_ message: String) {
        Task { @MainActor in
            ActivityLogger.shared.log(.health, message)
        }
    }
}

private extension String {
    /// Short forms for HealthKit identifier raw values to keep log lines compact.
    /// e.g. "HKQuantityTypeIdentifierHeartRate" -> "heartRate"
    var shortHK: String {
        let prefix = "HKQuantityTypeIdentifier"
        if hasPrefix(prefix) {
            let trimmed = String(dropFirst(prefix.count))
            return trimmed.prefix(1).lowercased() + trimmed.dropFirst()
        }
        return self
    }
}

private extension HealthKitManager {
    func recordHealthError(_ message: String) {
        let now = Date()
        lastErrorAt = now
        lastErrorMessage = message
        if let first = errorHistory.first,
           first.message == message,
           now.timeIntervalSince(first.timestamp) < Self.errorDedupWindow {
            suppressedDuplicateErrors += 1
            return
        }

        errorHistory.insert(HealthNetworkError(timestamp: now, message: message), at: 0)
        if errorHistory.count > Self.maxErrorHistoryCount {
            errorHistory.removeLast()
        }
    }
}
