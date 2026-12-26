import XCTest
@testable import recall

final class HubRawEventTests: XCTestCase {
    func testTheSameBatchKeepsItsIdentityAndADifferentOneDoesNot() {
        let items = [Data("{\"a\":1}".utf8), Data("{\"a\":2}".utf8)]
        let payload = HubRawEvent.sourcePayload(items: items, deleted: ["x"])
        XCTAssertEqual(String(data: payload, encoding: .utf8), "{\"deleted\":[\"x\"],\"items\":[{\"a\":1},{\"a\":2}]}")
        let time = Date(timeIntervalSince1970: 1)
        XCTAssertEqual(HubRawEvent.observationID(for: payload, occurredAt: time),
                       HubRawEvent.observationID(for: HubRawEvent.sourcePayload(items: items, deleted: ["x"]), occurredAt: time))
        XCTAssertNotEqual(HubRawEvent.observationID(for: payload, occurredAt: time),
                          HubRawEvent.observationID(for: payload, occurredAt: time.addingTimeInterval(1)))
    }

    func testABatchFitsAndIsAcceptedByTheProducerContract() throws {
        let item = Data("{\"uuid\":\"00000000-0000-0000-0000-000000000000\",\"value\":72.5}".utf8)
        let payload = HubRawEvent.sourcePayload(items: Array(repeating: item, count: HubRawStream.maxItemsPerEvent), deleted: [])
        let envelope = try HubProducerContract.makeEnvelope(
            route: .healthSamples, deviceID: "fixture-device",
            observationID: HubRawEvent.observationID(for: payload, occurredAt: Date(timeIntervalSince1970: 0)),
            occurredAt: Date(timeIntervalSince1970: 0), timeBasis: "batched_at", sourcePayloadJSON: payload
        )
        XCTAssertEqual(envelope.route.kind, "recall.health-samples.v1")
        XCTAssertEqual(envelope.route.domain, "health")
    }

    /// The bytes Hub receives and the batch identity is computed from.
    func testAReadingIsEncodedWithMillisecondsAndInAFixedOrder() throws {
        let level = RawBatteryLevel(at: Date(timeIntervalSince1970: 1.25), percent: 80, state: "charging")
        XCTAssertEqual(String(data: try HubRawEvent.encoder.encode(level), encoding: .utf8),
                       "{\"at\":\"1970-01-01T00:00:01.250Z\",\"percent\":80,\"state\":\"charging\"}")
        // Eight keys: an unsorted encoder would not land on this order by chance.
        let motion = RawMotionActivity(at: Date(timeIntervalSince1970: 0), stationary: true, walking: false, running: false,
                                       cycling: false, automotive: false, unknown: false, confidence: 2)
        XCTAssertEqual(String(data: try HubRawEvent.encoder.encode(motion), encoding: .utf8),
                       "{\"at\":\"1970-01-01T00:00:00.000Z\",\"automotive\":false,\"confidence\":2,\"cycling\":false,"
                       + "\"running\":false,\"stationary\":true,\"unknown\":false,\"walking\":false}")
    }

    /// A motion reading equal to the last one is not sent, so a difference that goes unseen is
    /// a reading lost.
    func testAMotionReadingIsTheSameOnlyWhenEveryFlagAndTheConfidenceAre() {
        func reading(_ set: Int? = nil, at: Double = 0, confidence: Int = 1) -> RawMotionActivity {
            RawMotionActivity(at: Date(timeIntervalSince1970: at), stationary: set == 0, walking: set == 1, running: set == 2,
                              cycling: set == 3, automotive: set == 4, unknown: set == 5, confidence: confidence)
        }
        XCTAssertFalse(reading().sameReading(as: nil))
        XCTAssertTrue(reading().sameReading(as: reading(at: 60)))
        XCTAssertFalse(reading().sameReading(as: reading(confidence: 2)))
        for flag in 0..<6 { XCTAssertFalse(reading().sameReading(as: reading(flag)), "flag \(flag)") }
    }
}
