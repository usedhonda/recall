import XCTest
@testable import recall

/// What the buffer itself holds; `RingBufferStreamTests` covers the reader's side.
final class RingBufferEdgeTests: XCTestCase {
    func testCountIsWhatWasWrittenUntilTheBufferIsFull() {
        let buffer = RingBuffer(capacity: 8)
        buffer.write([1, 2, 3])
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.read(lastSamples: 8), [1, 2, 3])
        XCTAssertEqual(buffer.read(lastSamples: 0), [])
        XCTAssertEqual(buffer.read(lastSamples: -1), [])
    }

    func testWritingContinuesInOrderAfterABlockLargerThanTheBuffer() {
        let buffer = RingBuffer(capacity: 4)
        buffer.write([1, 2])
        buffer.write([3, 4, 5, 6, 7, 8])
        buffer.write([9])
        XCTAssertEqual(buffer.read(lastSamples: 4), [6, 7, 8, 9])
    }

    func testResetLeavesNoOldAudio() {
        let buffer = RingBuffer(capacity: 4)
        buffer.write([1, 2, 3])
        buffer.reset()
        XCTAssertEqual(buffer.count, 0)
        buffer.write([4])
        XCTAssertEqual(buffer.read(lastSamples: 4), [4])
    }

    /// The watchdog restarts the engine when this stops moving.
    func testEachWriteMovesTheLastWriteTime() throws {
        let buffer = RingBuffer(capacity: 4)
        let created = buffer.lastWriteTime
        Thread.sleep(forTimeInterval: 0.01)
        buffer.write([1])
        XCTAssertGreaterThan(buffer.lastWriteTime, created)
    }
}
