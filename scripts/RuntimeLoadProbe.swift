#if targetEnvironment(simulator)
import Darwin
import SmartRingKit
import XCTest
@testable import recall

// Copy into Tests/recallTests only for a dedicated measurement run.
final class RuntimeLoadProbe: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func sample() throws -> rusage_info_v4 {
        typealias ReadUsage = @convention(c) (Int32, Int32, UnsafeMutableRawPointer) -> Int32
        let symbol = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pid_rusage"))
        let read = unsafeBitCast(symbol, to: ReadUsage.self)
        var usage = rusage_info_v4()
        guard read(getpid(), RUSAGE_INFO_V4, &usage) == 0 else { throw POSIXError(.EIO) }
        return usage
    }

    private func cpuNanoseconds() throws -> Int64 {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw POSIXError(.EIO) }
        let seconds = usage.ru_utime.tv_sec + usage.ru_stime.tv_sec
        let micros = Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)
        return Int64(seconds) * 1_000_000_000 + micros * 1_000
    }

    private func size() throws -> Int {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
        return try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    private func measure<T>(_ label: String, _ operation: () async throws -> T) async throws -> T {
        let initial = try size()
        let before = try sample()
        let initialCPU = try cpuNanoseconds()
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try await operation()
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        let after = try sample()
        let cpu = try cpuNanoseconds() - initialCPU
        let written = after.ri_diskio_byteswritten - before.ri_diskio_byteswritten
        print("LOAD,\(label),\(elapsed),\(cpu),\(after.ri_resident_size),\(written),\(try size() - initial)")
        return result
    }

    func testLoad() async throws {
        let usage = try sample()
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let age = (mach_absolute_time() - usage.ri_proc_start_abstime) * UInt64(scale.numer) / UInt64(scale.denom)
        print("START,\(age),\(try cpuNanoseconds()),\(usage.ri_resident_size),\(usage.ri_diskio_byteswritten)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let routes: [HubRecallRoute] = [.audioOriginal, .gpsDelivery, .healthSnapshot, .glassesOriginal, .nowPlaying]
        let budget = try HubDurableOutbox.LaneBudget(maxBytes: 32_000_000, maxItems: 2000, maxTombstones: 2000)
        let budgets = Dictionary(uniqueKeysWithValues: routes.map { ($0.rawValue, budget) })
        let url = root.appendingPathComponent("outbox.sqlite")
        let box = try await measure("open") { try HubDurableOutbox(url: url, budgets: budgets) }
        try await measure("idle") { try await Task.sleep(for: .seconds(5)) }
        let clock = Date(timeIntervalSince1970: 1)
        for route in routes {
            let original = [.audioOriginal, .glassesOriginal].contains(route) ? Data(repeating: 1, count: 65536) : nil
            try await measure(route.rawValue) {
                for index in 0..<100 {
                    let event = try HubProducerContract.makeEnvelope(route: route, deviceID: "fixture",
                        observationID: "load-\(index)", occurredAt: clock, timeBasis: "timestamp",
                        sourcePayloadJSON: Data("{}".utf8), originalBytes: original)
                    try await box.enqueue(event)
                }
            }
            let pending = try await box.pendingBytes(lane: route.rawValue)
            XCTAssertGreaterThan(pending, 0)
            print("PENDING,\(route.rawValue),\(pending)")
        }

        let ring = try SmartRingStore(url: root.appendingPathComponent("ring.sqlite"), uploadFloor: .distantPast)
        let samples = try (0..<60).map { i -> SmartRingSample in
            let minute = UInt8(i / 10 * 16 + i % 10)
            let record = try RingPacketDecoder.hrvRecord(Data([
                0x56, 0, 0, 0x24, 0x02, 0x29, 0x12, minute, 0, 42, 0, 65, 30, 0, 0
            ]))
            return try SmartRingSample(record: record, peripheralID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                                       firmware: "0.7.5.0", timeZone: TimeZone(secondsFromGMT: 0)!)
        }
        for expected in [60, 0] {
            let added = try await measure("ring-\(expected)") { try await ring.merge(samples, capturedAt: clock) }
            XCTAssertEqual(added, expected)
        }
        let reopened = try await measure("reopen") { try HubDurableOutbox(url: url, budgets: budgets) }
        for lane in [HubRecallRoute.gpsDelivery.rawValue, HubRecallRoute.healthSnapshot.rawValue] {
            try await measure("recover-\(lane)") {
                for index in 1...100 {
                    let next = try await reopened.leaseNext(lane: lane, duration: 60)
                    let lease = try XCTUnwrap(next)
                    let receipt: [String: Any] = [
                        "receipt_version": 1, "source": "recall", "external_id": lease.externalID,
                        "event_id": UUID().uuidString.lowercased(), "sha256": NSNull(),
                        "byte_length": 0, "ingest_sequence": index
                    ]
                    let data = try JSONSerialization.data(withJSONObject: ["storage_receipt": receipt])
                    try await reopened.acknowledge(responseData: data, externalID: lease.externalID)
                }
            }
            let remaining = try await reopened.pendingBytes(lane: lane)
            XCTAssertEqual(remaining, 0)
        }
        let admission = AudioTapAdmission()
        let token = admission.open()
        let buffer = RingBuffer(capacity: 48000)
        let frame = [Float](repeating: 0.1, count: 512)
        try await measure("capture") {
            for _ in 0..<300 { admission.write(frame, token: token, to: buffer) }
        }
        let tail = try await measure("stop-read") {
            admission.close()
            admission.write([99], token: token, to: buffer)
            return buffer.read(after: 300 * 512 - 48000).0
        }
        XCTAssertEqual(buffer.totalWritten, 300 * 512)
        XCTAssertEqual(tail.count, 48000)
        try await measure("stopped") { try await Task.sleep(for: .seconds(5)) }
    }
}
#endif
