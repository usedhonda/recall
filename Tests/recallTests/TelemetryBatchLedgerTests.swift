import XCTest
@testable import recall

final class TelemetryBatchLedgerTests: XCTestCase {
    func testLaneAFailureCannotReuseNowPlayingDisabledFrozenBatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("body.json")
        let frozen = Data("{\"samples\":[],\"nowPlaying\":{\"title\":\"fixture\"}}".utf8)
        try frozen.write(to: file)
        let ledger = TelemetryBatchLedger(url: root.appendingPathComponent("batches.json"))
        let sample = UUID()
        let row = try await ledger.create(sampleIDs: [sample], healthIncluded: false,
                                          nowPlayingIncluded: true, requestFile: file)
        let existingValue = await ledger.pendingBatch(sampleIDs: [sample], healthIncluded: false)
        let existing = try XCTUnwrap(existingValue)
        var backgroundTasks = 0
        do {
            throw URLError(.networkConnectionLost) // Lane A failure enters Lane B.
        } catch {
            let scheduled = await TelemetryUploader.scheduleLegacyBatch(existing,
                disabled: [HubRecallRoute.nowPlaying.rawValue]) { backgroundTasks += 1 }
            XCTAssertFalse(scheduled)
        }
        XCTAssertEqual(backgroundTasks, 0)
        XCTAssertEqual(try Data(contentsOf: file), frozen)
        let retained = await ledger.batch(id: row.id)
        XCTAssertEqual(retained?.state, .pending)
        XCTAssertNil(retained?.taskDescription)
    }

    func testSchedulingPersistsOwnershipUntilVerifiedDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("batches.json")
        let body = root.appendingPathComponent("request.json")
        try Data("{}".utf8).write(to: body)
        let id = UUID()
        let first = TelemetryBatchLedger(url: path)
        let row = try await first.create(sampleIDs: [id], healthIncluded: false, requestFile: body)
        try await first.setTaskDescription(row.id.uuidString, for: row.id)
        let reopened = TelemetryBatchLedger(url: path)
        let pendingValue = await reopened.pendingBatch(sampleIDs: [id], healthIncluded: false)
        let pending = try XCTUnwrap(pendingValue)
        XCTAssertEqual(pending.id, row.id)
        XCTAssertEqual(pending.state, .pending)
        let protectedIDs = try await reopened.receiptProtectionIDs()
        XCTAssertEqual(protectedIDs, [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: body.path))
        let scheduled = await reopened.batch(forTaskDescription: row.id.uuidString)
        XCTAssertEqual(scheduled?.id, row.id, "a relaunch finds the batch a finished task belongs to")
        _ = try await reopened.recordOutcome(row.id, location: true, health: false)
        let finished = await reopened.batch(forTaskDescription: row.id.uuidString)
        XCTAssertNil(finished, "a second callback of the same task finds nothing to do")
        let remaining = await reopened.pending()
        XCTAssertTrue(remaining.isEmpty)
        let retiredIDs = try await reopened.receiptProtectionIDs()
        XCTAssertTrue(retiredIDs.isEmpty)
    }

    func testMissingTaskClearsIdentityButRetainsSameBatchAndBody() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("batches.json")
        let body = root.appendingPathComponent("request.json")
        try Data("frozen".utf8).write(to: body)
        let id = UUID()
        let ledger = TelemetryBatchLedger(url: path)
        let row = try await ledger.create(sampleIDs: [id], healthIncluded: true, requestFile: body)
        try await ledger.setTaskDescription("task", for: row.id)
        try await ledger.clearTaskDescription(row.id)
        let retryValue = await ledger.pendingBatch(sampleIDs: [id], healthIncluded: true)
        let retry = try XCTUnwrap(retryValue)
        XCTAssertEqual(retry.id, row.id)
        XCTAssertNil(retry.taskDescription)
        XCTAssertEqual(try Data(contentsOf: body), Data("frozen".utf8))
    }

    func testCallbackReducerAcceptsDuplicateIDsAndRejectsPartialBatch() {
        let first = UUID(), second = UUID()
        let duplicate = TelemetryResponse(received: 0, nextMinIntervalSec: nil,
                                          acknowledgedIDs: [first.uuidString, second.uuidString], healthReceived: false)
        XCTAssertTrue(TelemetryUploader.accepted(duplicate, sampleIDs: [first, second]))
        let partial = TelemetryResponse(received: 1, nextMinIntervalSec: nil,
                                        acknowledgedIDs: [first.uuidString], healthReceived: false)
        XCTAssertFalse(TelemetryUploader.accepted(partial, sampleIDs: [first, second]))
    }

    func testMixedGPSHealthRetainsFrozenBodyUntilHealthACK() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("batches.json"), body = root.appendingPathComponent("body")
        try Data("frozen".utf8).write(to: body)
        let ledger = TelemetryBatchLedger(url: path), sample = UUID()
        let row = try await ledger.create(sampleIDs: [sample], healthIncluded: true, healthDeliveryID: UUID().uuidString, requestFile: body)
        let partialValue = try await ledger.recordOutcome(row.id, location: true, health: false)
        let partial = try XCTUnwrap(partialValue)
        XCTAssertEqual(partial.state, .pending); XCTAssertTrue(partial.locationDelivered); XCTAssertFalse(partial.healthDelivered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: body.path))
        let completeValue = try await ledger.recordOutcome(row.id, location: true, health: true)
        let complete = try XCTUnwrap(completeValue)
        XCTAssertEqual(complete.state, .delivered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: body.path))
    }
    func testBackgroundCompletionWaitsForPersistenceIncludingFailure() {
        let state = TelemetryCallbackState()
        state.append(Data("first".utf8), taskID: 1)
        state.append(Data("second".utf8), taskID: 1)
        XCTAssertEqual(state.beginCompletion(1), Data("firstsecond".utf8))
        state.finishEvents()
        XCTAssertFalse(state.consumeFinished())
        state.endCompletion()
        XCTAssertTrue(state.consumeFinished())
        XCTAssertFalse(state.consumeFinished())
    }

    func testUnreadableLedgerDoesNotOverwritePriorOwnership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("batches.json")
        let corrupt = Data("not-json".utf8)
        try corrupt.write(to: path)
        let ledger = TelemetryBatchLedger(url: path)
        do {
            _ = try await ledger.receiptProtectionIDs()
            XCTFail("unreadable ownership must not authorize receipt cleanup")
        } catch {}
        do {
            _ = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false,
                requestFile: root.appendingPathComponent("request.json"))
            XCTFail("corrupt ledger must refuse admission")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: path), corrupt)
    }

    @MainActor
    func testHubOnlyHealthPendingReloadsAndCompletesWithoutRequestFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("batches.json")
        let ledger = TelemetryBatchLedger(url: path)
        let deliveryID = UUID().uuidString
        try await ledger.recordHubHealthPending(deliveryID: deliveryID, fingerprint: "fp", externalID: "hub-id")
        let reopened = TelemetryBatchLedger(url: path)
        let pendingValue = await reopened.pendingHealth(deliveryID: deliveryID)
        let pending = try XCTUnwrap(pendingValue)
        do { _ = try await reopened.ensureRequestFile(for: pending); XCTFail("Hub-only row has no request file") } catch {}
        var notifications = 0
        let notify: @MainActor (String, String) -> Bool = { id, fingerprint in
            XCTAssertEqual(id, deliveryID)
            XCTAssertEqual(fingerprint, "fp")
            notifications += 1
            return true
        }
        let wrong = try await reopened.acknowledgeHubHealth(externalID: "other-hub-id", notify: notify)
        XCTAssertFalse(wrong)
        XCTAssertEqual(notifications, 0)
        let unavailable = try await reopened.acknowledgeHubHealth(externalID: "hub-id", notify: { _, _ in false })
        XCTAssertFalse(unavailable)
        let correct = try await reopened.acknowledgeHubHealth(externalID: "hub-id", notify: notify)
        XCTAssertTrue(correct)
        let duplicate = try await reopened.acknowledgeHubHealth(externalID: "hub-id", notify: notify)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(notifications, 1)
        let completedValue = await reopened.batch(id: pending.id)
        let completed = try XCTUnwrap(completedValue)
        XCTAssertEqual(completed.state, .delivered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testMixedBatchRouteGateRetainsWhenContainedHealthLegacyDisabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = TelemetryBatchLedger(url: root.appendingPathComponent("batches.json"))
        let file = root.appendingPathComponent("body")
        try Data("frozen".utf8).write(to: file)
        let row = try await ledger.create(sampleIDs: [UUID()], healthIncluded: true, nowPlayingIncluded: true, requestFile: file)
        XCTAssertFalse(TelemetryUploader.legacyRoutesAllowed(row, disabled: [HubRecallRoute.healthSnapshot.rawValue]))
        XCTAssertFalse(TelemetryUploader.legacyRoutesAllowed(row, disabled: [HubRecallRoute.nowPlaying.rawValue]))
        XCTAssertFalse(TelemetryUploader.legacyRoutesAllowed(row, disabled: [HubRecallRoute.gpsDelivery.rawValue]))
        XCTAssertTrue(TelemetryUploader.legacyRoutesAllowed(row, disabled: []))
        let retained = await ledger.batch(id: row.id)
        XCTAssertEqual(retained?.state, .pending)
        XCTAssertEqual(try Data(contentsOf: file), Data("frozen".utf8))
        let healthOnly = try await ledger.create(sampleIDs: [], healthIncluded: true, nowPlayingIncluded: true, requestFile: file)
        XCTAssertFalse(TelemetryUploader.legacyRoutesAllowed(healthOnly, disabled: [HubRecallRoute.nowPlaying.rawValue]))
        let path = root.appendingPathComponent("batches.json")
        // Codable dictionaries with UUID keys encode alternating key/value entries.
        var oldRows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [Any])
        for index in stride(from: 1, to: oldRows.count, by: 2) {
            var row = try XCTUnwrap(oldRows[index] as? [String: Any])
            row.removeValue(forKey: "nowPlayingIncluded")
            row.removeValue(forKey: "routeMetadataKnown")
            oldRows[index] = row
        }
        try JSONSerialization.data(withJSONObject: oldRows).write(to: path)
        let oldLedger = TelemetryBatchLedger(url: path)
        let oldValue = await oldLedger.batch(id: row.id)
        let old = try XCTUnwrap(oldValue)
        XCTAssertFalse(old.routeMetadataKnown)
        XCTAssertTrue(TelemetryUploader.legacyRoutesAllowed(old, disabled: []))
        XCTAssertFalse(TelemetryUploader.legacyRoutesAllowed(old, disabled: [HubRecallRoute.nowPlaying.rawValue]))
        try await oldLedger.clearTaskDescription(row.id)
        let reloaded = TelemetryBatchLedger(url: path)
        let roundTrip = await reloaded.batch(id: row.id)
        XCTAssertEqual(roundTrip?.routeMetadataKnown, false)
    }

    // MARK: - Rules of the ledger alone

    private func makeLedger() throws -> (ledger: TelemetryBatchLedger, url: URL, body: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("batches.json"), body = root.appendingPathComponent("body")
        try Data("frozen".utf8).write(to: body)
        return (TelemetryBatchLedger(url: url), url, body)
    }

    func testABatchOwesOnlyWhatItCarries() async throws {
        let (ledger, url, body) = try makeLedger()
        let location = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false, requestFile: body)
        XCTAssertFalse(location.locationDelivered); XCTAssertTrue(location.healthDelivered)
        XCTAssertFalse(location.nowPlayingIncluded); XCTAssertTrue(location.routeMetadataKnown)
        let health = try await ledger.create(sampleIDs: [], healthIncluded: true, requestFile: body)
        XCTAssertTrue(health.locationDelivered); XCTAssertFalse(health.healthDelivered)

        let refused = try await ledger.recordOutcome(location.id, location: false, health: true)
        XCTAssertEqual(refused?.state, .pending)
        // The answers arrive one at a time, also across a relaunch.
        let both = try await ledger.create(sampleIDs: [UUID()], healthIncluded: true, requestFile: body)
        _ = try await ledger.recordOutcome(both.id, location: false, health: true)
        let complete = try await TelemetryBatchLedger(url: url).recordOutcome(both.id, location: true, health: false)
        XCTAssertEqual(complete?.state, .delivered)
    }

    func testRowsWrittenBeforeTheDeliveryFlagsStillOweTheirContent() async throws {
        let (ledger, url, body) = try makeLedger()
        let location = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false, requestFile: body)
        let health = try await ledger.create(sampleIDs: [], healthIncluded: true, requestFile: body)
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any])
        for index in stride(from: 1, to: stored.count, by: 2) {
            var row = try XCTUnwrap(stored[index] as? [String: Any])
            ["nowPlayingIncluded", "routeMetadataKnown", "locationDelivered", "healthDelivered"].forEach { row[$0] = nil }
            stored[index] = row
        }
        try JSONSerialization.data(withJSONObject: stored).write(to: url)
        let reopened = TelemetryBatchLedger(url: url)
        let locationValue = await reopened.batch(id: location.id), healthValue = await reopened.batch(id: health.id)
        let oldLocation = try XCTUnwrap(locationValue), oldHealth = try XCTUnwrap(healthValue)
        XCTAssertFalse(oldLocation.locationDelivered); XCTAssertTrue(oldLocation.healthDelivered)
        XCTAssertTrue(oldHealth.locationDelivered); XCTAssertFalse(oldHealth.healthDelivered)
        XCTAssertFalse(oldLocation.nowPlayingIncluded)
        XCTAssertFalse(oldLocation.routeMetadataKnown, "what an old row carried is unknown, not absent")
    }

    func testABatchIsReusedOnlyForTheSameContentWhileItIsPending() async throws {
        let (ledger, _, body) = try makeLedger()
        let first = UUID(), second = UUID()
        let row = try await ledger.create(sampleIDs: [first, second], healthIncluded: false, requestFile: body)
        let reordered = await ledger.pendingBatch(sampleIDs: [second, first], healthIncluded: false)
        XCTAssertEqual(reordered?.id, row.id)
        let withHealth = await ledger.pendingBatch(sampleIDs: [first, second], healthIncluded: true)
        XCTAssertNil(withHealth)
        let part = await ledger.pendingBatch(sampleIDs: [first], healthIncluded: false)
        XCTAssertNil(part)
        let overlap = await ledger.hasPendingOverlap(sampleIDs: [second, UUID()])
        XCTAssertTrue(overlap)
        let separate = await ledger.hasPendingOverlap(sampleIDs: [UUID()])
        XCTAssertFalse(separate)

        _ = try await ledger.recordOutcome(row.id, location: true, health: false)
        let retired = await ledger.pendingBatch(sampleIDs: [first, second], healthIncluded: false)
        XCTAssertNil(retired)
        let released = await ledger.hasPendingOverlap(sampleIDs: [first])
        XCTAssertFalse(released)
        try await ledger.clearTaskDescription(row.id)
        let again = try await ledger.recordOutcome(row.id, location: true, health: true)
        XCTAssertNil(again, "a delivered batch has no second outcome")
    }

    func testTheRequestFileIsFoundBesideTheLedgerAfterTheContainerMoved() async throws {
        let (ledger, url, body) = try makeLedger()
        let moved = URL(fileURLWithPath: "/old-container/Documents").appendingPathComponent(body.lastPathComponent)
        let row = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false, requestFile: moved)
        let found = try await ledger.ensureRequestFile(for: row)
        XCTAssertEqual(found.path, url.deletingLastPathComponent().appendingPathComponent("body").path)
        try FileManager.default.removeItem(at: body)
        do { _ = try await ledger.ensureRequestFile(for: row); XCTFail("the body is gone") } catch {}
    }

    func testOnlyTheNewestDeliveredBatchesAreKept() async throws {
        let (ledger, _, body) = try makeLedger()
        let waiting = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false, requestFile: body)
        var delivered: [UUID] = []
        for _ in 0..<66 {
            let row = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false, requestFile: body)
            _ = try await ledger.recordOutcome(row.id, location: true, health: false)
            delivered.append(row.id)
        }
        var kept: [UUID] = []
        for id in delivered where await ledger.batch(id: id) != nil { kept.append(id) }
        XCTAssertEqual(kept, Array(delivered.suffix(64)))
        let owed = await ledger.pending()
        XCTAssertEqual(owed.map(\.id), [waiting.id], "an undelivered batch never ages out")
    }

    func testOneHealthDeliveryKeepsOneHubIdentity() async throws {
        let (ledger, _, _) = try makeLedger()
        try await ledger.recordHubHealthPending(deliveryID: "d", fingerprint: "f", externalID: "hub")
        try await ledger.recordHubHealthPending(deliveryID: "d", fingerprint: "f", externalID: "hub")
        let rows = await ledger.pending()
        XCTAssertEqual(rows.count, 1, "the same binding again is a retry")
        XCTAssertEqual(rows.first?.healthDelivered, false)
        XCTAssertEqual(rows.first?.locationDelivered, true)
        XCTAssertEqual(rows.first?.healthIncluded, true)
        XCTAssertEqual(rows.first?.nowPlayingIncluded, false)
        for (fingerprint, external) in [("other", "hub"), ("f", "other")] {
            do {
                try await ledger.recordHubHealthPending(deliveryID: "d", fingerprint: fingerprint, externalID: external)
                XCTFail("a delivery must not change what it stands for")
            } catch {}
        }
        try await ledger.recordHubHealthPending(deliveryID: "next", fingerprint: "f", externalID: "hub-2")
        let both = await ledger.pending()
        XCTAssertEqual(both.count, 2)
    }

    func testAHealthOnlyLookupNeverReturnsABatchThatAlsoCarriesPositions() async throws {
        let (ledger, _, body) = try makeLedger()
        _ = try await ledger.create(sampleIDs: [UUID()], healthIncluded: true, healthDeliveryID: "d", requestFile: body)
        _ = try await ledger.create(sampleIDs: [UUID()], healthIncluded: false, requestFile: body)
        let mixed = await ledger.pendingHealth(deliveryID: "d")
        XCTAssertNil(mixed)
        let healthOnly = try await ledger.create(sampleIDs: [], healthIncluded: true, healthDeliveryID: "d", requestFile: body)
        let found = await ledger.pendingHealth(deliveryID: "d")
        XCTAssertEqual(found?.id, healthOnly.id)
        let other = await ledger.pendingHealth(deliveryID: "e")
        XCTAssertNil(other)
    }
}
