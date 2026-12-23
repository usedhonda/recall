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
}
