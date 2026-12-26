import XCTest
@testable import recall

/// Admission stand-in: slow enough that a second flush always starts while the first batch
/// is still being admitted.
private actor SlowAdmission {
    private(set) var batches: [[Int]] = []
    private(set) var inFlight = 0
    private(set) var mostInFlight = 0
    private var failuresLeft: Int

    init(failures: Int = 0) { failuresLeft = failures }

    func admit(_ items: [Data]) async throws {
        inFlight += 1
        mostInFlight = max(mostInFlight, inFlight)
        defer { inFlight -= 1 }
        try await Task.sleep(for: .milliseconds(40))
        if failuresLeft > 0 {
            failuresLeft -= 1
            throw CocoaError(.fileWriteOutOfSpace)
        }
        batches.append(try items.map { try JSONDecoder().decode(Int.self, from: $0) })
    }
}

final class HubRawStreamTests: XCTestCase {
    /// Two flushes of one route used to send the same batch twice; the second then removed
    /// items that were already gone and ended the process (25 crash reports by 2026-12-23).
    func testOverlappingFlushesDeliverEveryItemOnceInOrder() async throws {
        let admission = SlowAdmission()
        let stream = HubRawStream { _, items in try await admission.admit(items) }
        for value in 0..<5 { await stream.append(value, route: .gpsTrack) }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { await stream.flush(.gpsTrack) } }
            group.addTask {
                // Arrives while the first batch is in flight and must not be lost.
                try? await Task.sleep(for: .milliseconds(10))
                await stream.append(5, route: .gpsTrack)
            }
        }

        let delivered = await admission.batches.flatMap { $0 }
        XCTAssertEqual(delivered, [0, 1, 2, 3, 4, 5])
        let mostInFlight = await admission.mostInFlight
        XCTAssertEqual(mostInFlight, 1, "one admission per route at a time")
    }

    func testABusyRouteDoesNotHoldBackAnotherRoute() async throws {
        let admission = SlowAdmission()
        let stream = HubRawStream { _, items in try await admission.admit(items) }
        await stream.append(1, route: .gpsTrack)
        await stream.append(2, route: .motionActivity)
        async let gps: Void = stream.flush(.gpsTrack)
        async let motion: Void = stream.flush(.motionActivity)
        _ = await (gps, motion)

        let delivered = await admission.batches.flatMap { $0 }.sorted()
        XCTAssertEqual(delivered, [1, 2])
        let mostInFlight = await admission.mostInFlight
        XCTAssertEqual(mostInFlight, 2)
    }

    func testARefusedBatchIsKeptAndTheNextFlushSendsIt() async throws {
        let admission = SlowAdmission(failures: 1)
        let stream = HubRawStream { _, items in try await admission.admit(items) }
        for value in 0..<3 { await stream.append(value, route: .gpsTrack) }
        await stream.flush(.gpsTrack)
        let refused = await admission.batches
        XCTAssertTrue(refused.isEmpty)

        await stream.append(3, route: .gpsTrack)
        await stream.flush(.gpsTrack)
        let delivered = await admission.batches.flatMap { $0 }
        XCTAssertEqual(delivered, [0, 1, 2, 3], "a refusal must not leave the route stuck")
    }

    /// Nothing outside the stream calls `flush`: these cover the only ways a reading leaves it.
    private func settled(_ admission: SlowAdmission, items count: Int, within limit: Duration = .seconds(5)) async throws -> [[Int]] {
        let deadline = ContinuousClock.now + limit
        while await admission.batches.reduce(0, { $0 + $1.count }) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Long enough for a surplus flush to show itself.
        try await Task.sleep(for: .milliseconds(150))
        return await admission.batches
    }

    func testAppendedReadingsFlushThemselvesAsOneBatchAndSoDoLaterOnes() async throws {
        let admission = SlowAdmission()
        let stream = HubRawStream(flushDelay: .milliseconds(200)) { _, items in try await admission.admit(items) }
        for value in 0..<3 { await stream.append(value, route: .gpsTrack) }
        let atOnce = await admission.batches
        XCTAssertTrue(atOnce.isEmpty, "readings wait so that they share one request")
        let first = try await settled(admission, items: 3)
        XCTAssertEqual(first, [[0, 1, 2]])

        await stream.append(3, route: .gpsTrack)
        let second = try await settled(admission, items: 4)
        XCTAssertEqual(second, [[0, 1, 2], [3]])
    }

    func testARefusedBatchIsRetriedWithoutANewReading() async throws {
        let admission = SlowAdmission(failures: 2)
        let stream = HubRawStream(flushDelay: .milliseconds(100)) { _, items in try await admission.admit(items) }
        await stream.append(1, route: .gpsTrack)
        let delivered = try await settled(admission, items: 1)
        XCTAssertEqual(delivered, [[1]])
    }

    func testAFullBatchDoesNotWaitAndNoBatchExceedsTheLimit() async throws {
        let admission = SlowAdmission()
        let stream = HubRawStream(flushDelay: .seconds(600)) { _, items in try await admission.admit(items) }
        let limit = HubRawStream.maxItemsPerEvent
        for value in 0..<(limit - 1) { await stream.append(value, route: .gpsTrack) }
        try await Task.sleep(for: .milliseconds(150))
        let early = await admission.batches
        XCTAssertTrue(early.isEmpty)

        await stream.append(limit - 1, route: .gpsTrack)
        let full = try await settled(admission, items: limit)
        XCTAssertEqual(full, [Array(0..<limit)], "the reading that fills the batch sends it")
    }

    func testWhatArrivesDuringAFullBatchGoesOutInTheNextOne() async throws {
        let admission = SlowAdmission()
        let stream = HubRawStream(flushDelay: .seconds(600)) { _, items in try await admission.admit(items) }
        let limit = HubRawStream.maxItemsPerEvent
        for value in 0...limit { await stream.append(value, route: .gpsTrack) }
        let delivered = try await settled(admission, items: limit + 1)
        XCTAssertEqual(delivered.flatMap { $0 }, Array(0...limit))
        XCTAssertLessThanOrEqual(delivered.map(\.count).max() ?? 0, limit)
    }
}
