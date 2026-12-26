import XCTest
@testable import recall

final class HealthSampleLedgerTests: XCTestCase {
    private func sample(_ uuid: String, value: Double = 70, type: String = "hr", start: Double = 1, end: Double = 2,
                        unit: String = "count/min", text: String? = nil, bundle: String = "ring",
                        duration: Double? = nil) -> RawHealthSample {
        RawHealthSample(uuid: uuid, type: type, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end),
                        value: value, unit: unit, valueText: text, source: "ring", sourceBundleId: bundle,
                        sourceVersion: nil, deviceModel: nil, durationSeconds: duration)
    }

    func testARewriteWithTheSameContentSendsNothing() {
        var ledger = HealthSampleLedger()
        XCTAssertEqual(ledger.news(items: [sample("a")], deleted: []).items.map(\.uuid), ["a"])
        let rewrite = ledger.news(items: [sample("b")], deleted: ["a"])
        XCTAssertTrue(rewrite.items.isEmpty)
        XCTAssertTrue(rewrite.deleted.isEmpty)
    }

    func testAChangedValueSendsTheNewSampleAndDeletesTheOld() {
        var ledger = HealthSampleLedger()
        _ = ledger.news(items: [sample("a")], deleted: [])
        let change = ledger.news(items: [sample("b", value: 71)], deleted: ["a"])
        XCTAssertEqual(change.items.map(\.uuid), ["b"])
        XCTAssertEqual(change.deleted, ["a"])
    }

    func testADeletionOfSomethingHubNeverGotIsNotSent() {
        var ledger = HealthSampleLedger()
        XCTAssertTrue(ledger.news(items: [], deleted: ["never-sent"]).deleted.isEmpty)
    }

    func testRemovingTheLastCopyDeletesTheUUIDHubHolds() {
        var ledger = HealthSampleLedger()
        _ = ledger.news(items: [sample("a")], deleted: [])
        _ = ledger.news(items: [sample("b")], deleted: ["a"])
        XCTAssertEqual(ledger.news(items: [], deleted: ["b"]).deleted, ["a"])
        // Hub dropped it, so the same reading coming back is news again.
        XCTAssertEqual(ledger.news(items: [sample("c")], deleted: []).items.map(\.uuid), ["c"])
    }

    func testPruningForgetsOldSamplesOnly() {
        var ledger = HealthSampleLedger()
        _ = ledger.news(items: [sample("old"), sample("kept", value: 71, end: 100)], deleted: [])
        ledger.prune(before: Date(timeIntervalSince1970: 100))
        // Forgotten: the same reading is news again, and its old uuid is owed no deletion.
        XCTAssertTrue(ledger.news(items: [], deleted: ["old"]).deleted.isEmpty)
        XCTAssertEqual(ledger.news(items: [sample("again")], deleted: []).items.map(\.uuid), ["again"])
        // Measured exactly at the cutoff: still tracked.
        XCTAssertEqual(ledger.news(items: [], deleted: ["kept"]).deleted, ["kept"])
    }

    func testEveryFieldThatChangesTheReadingMakesItNews() {
        let base = sample("base")
        let changed = [
            sample("type", type: "steps"), sample("start", start: 0), sample("end", end: 3), sample("value", value: 71),
            sample("unit", unit: "ms"), sample("text", text: "asleepREM"), sample("source", bundle: "watch"),
            sample("duration", duration: 5)
        ]
        var ledger = HealthSampleLedger()
        _ = ledger.news(items: [base], deleted: [])
        XCTAssertEqual(ledger.news(items: changed, deleted: []).items.map(\.uuid), changed.map(\.uuid))
    }

    // MARK: - On disk

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private var url: URL { folder.appendingPathComponent("ledger.sqlite") }
    private var legacy: URL { folder.appendingPathComponent("ledger.json") }
    private struct Refused: Error {}

    @MainActor
    private func record(_ store: HealthSampleLedgerStore, _ items: [RawHealthSample] = [], deleted: [String] = [],
                        cutoff: Date = .distantPast) async throws -> [String] {
        var admitted: [String] = []
        let count = try await store.record(items: items, deleted: deleted, prunedBefore: cutoff) { items, deleted in
            admitted = items.map(\.uuid) + deleted.map { "-" + $0 }
        }
        XCTAssertEqual(count, admitted.count)
        return admitted
    }

    @MainActor
    func testTheLedgerSurvivesReopening() async throws {
        var store = try HealthSampleLedgerStore(url: url)
        var admitted = try await record(store, [sample("a"), sample("b", value: 71)])
        XCTAssertEqual(admitted, ["a", "b"])
        admitted = try await record(store, [sample("a2")], deleted: ["b"])
        XCTAssertEqual(admitted, ["-b"])
        let before = store.ledger

        store = try HealthSampleLedgerStore(url: url)
        XCTAssertEqual(store.ledger, before)
        admitted = try await record(store, [sample("a3")], deleted: ["a"])
        XCTAssertEqual(admitted, [], "a rewrite is still recognised")
        admitted = try await record(store, deleted: ["a2", "a3"])
        XCTAssertEqual(admitted, ["-a"], "Hub is told about the uuid it holds")
        for name in ["c", "d", "e"] {
            store = try HealthSampleLedgerStore(url: url)
            admitted = try await record(store, [sample(name, text: name)])
            XCTAssertEqual(admitted, [name])
        }
        // Later pages of one run must not land on rows an earlier run left.
        for name in ["f", "g", "h"] {
            admitted = try await record(store, [sample(name, text: name)])
            XCTAssertEqual(admitted, [name])
        }
        XCTAssertEqual(try HealthSampleLedgerStore(url: url).ledger, store.ledger)
    }

    @MainActor
    func testARefusedBatchIsNotRemembered() async throws {
        let store = try HealthSampleLedgerStore(url: url)
        do {
            _ = try await store.record(items: [sample("a")], deleted: [], prunedBefore: .distantPast) { _, _ in throw Refused() }
            XCTFail("the refusal must reach the caller, which then keeps its anchor")
        } catch is Refused {}
        let admitted = try await record(store, [sample("a")])
        XCTAssertEqual(admitted, ["a"])
    }

    @MainActor
    func testAFailedSaveReachesTheCallerAndThePageCountsAsNewsAgain() async throws {
        let store = try HealthSampleLedgerStore(url: url)
        let other = try SQLiteFile(url: url)
        try other.run("BEGIN EXCLUSIVE")
        var admissions = 0
        do {
            _ = try await store.record(items: [sample("a")], deleted: [], prunedBefore: .distantPast) { _, _ in admissions += 1 }
            XCTFail("an unsaved page must not look recorded")
        } catch is SQLiteFile.Failure {}
        try other.run("ROLLBACK")
        XCTAssertEqual(admissions, 1)
        let admitted = try await record(store, [sample("a")])
        XCTAssertEqual(admitted, ["a"])
        XCTAssertEqual(try HealthSampleLedgerStore(url: url).ledger, store.ledger)
    }

    @MainActor
    func testAPageWritesOnlyItsOwnRows() async throws {
        let store = try HealthSampleLedgerStore(url: url)
        _ = try await record(store, [sample("a"), sample("b", value: 71), sample("old", value: 72, end: 1)])
        // Marks on disk that a rewrite of the whole ledger would wipe out.
        let other = try SQLiteFile(url: url)
        try other.run("UPDATE health_ledger SET hub_uuid='mark'")
        _ = try await record(store, [sample("a2"), sample("c", value: 73)], cutoff: Date(timeIntervalSince1970: 2))
        let rows = try other.rows("SELECT hub_uuid, live_uuids FROM health_ledger ORDER BY live_uuids") { $0.text(0) + ":" + $0.text(1) }
        XCTAssertEqual(rows, ["a:a a2", "mark:b", "c:c"])
    }

    @MainActor
    func testTheEarlierJSONIsTakenOverOnceAndLeftInPlace() async throws {
        var old = HealthSampleLedger()
        _ = old.news(items: [sample("a"), sample("a2"), sample("b", value: 71)], deleted: [])
        try JSONEncoder().encode(old).write(to: legacy)

        var store = try HealthSampleLedgerStore(url: url, legacy: legacy)
        XCTAssertEqual(store.ledger, old)
        let admitted = try await record(store, deleted: ["a", "a2"])
        XCTAssertEqual(admitted, ["-a"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        store = try HealthSampleLedgerStore(url: url, legacy: legacy)
        XCTAssertNotEqual(store.ledger, old, "the JSON is stale and must not be read again")
    }

    @MainActor
    func testJSONThatCannotBeReadIsTriedAgainInsteadOfStartingEmpty() throws {
        // A folder in its place fails to read, as a protected file does before the first unlock.
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        XCTAssertThrowsError(try HealthSampleLedgerStore(url: url, legacy: legacy))
        try FileManager.default.removeItem(at: legacy)
        var old = HealthSampleLedger()
        _ = old.news(items: [sample("a")], deleted: [])
        try JSONEncoder().encode(old).write(to: legacy)
        XCTAssertEqual(try HealthSampleLedgerStore(url: url, legacy: legacy).ledger, old)
    }
}
