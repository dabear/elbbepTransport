import XCTest
@testable import ElbbepTransport

/// What the transport announces and sends while a PPoGATT session opens.
@MainActor
final class PPoGATTVersionTests: XCTestCase {
    private let uuid = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    /// Version range [1,1], the app UUID, and session type 0.
    func testMetaValue() {
        let meta = [UInt8](PebbleTransport.metaValue(appUUID: uuid))
        XCTAssertEqual(meta.count, 19)
        XCTAssertEqual(Array(meta[0..<2]), [1, 1])
        XCTAssertEqual(Array(meta[2..<18]), Array(uuid.bytes))
        XCTAssertEqual(meta[18], 0)
    }

    /// Our reset complete carries the receive and transmit windows.
    func testResetCompletePayloadIsWindows() {
        XCTAssertEqual(PebbleTransport.windowPayload, [4, 4])
    }

    /// The send window is ours, capped by the watch's receive window.
    func testSendWindowFromResetComplete() {
        XCTAssertEqual(PebbleTransport.window(resetComplete: [0x1B, 19, 31]), 4)
        XCTAssertEqual(PebbleTransport.window(resetComplete: [0x1B, 2, 31]), 2)
        XCTAssertEqual(PebbleTransport.window(resetComplete: [0x1B, 0, 0]), 1)
        XCTAssertEqual(PebbleTransport.window(resetComplete: [0x1B]), 4)
    }

    func testSessionTakesTheWatchWindow() {
        let transport = PebbleTransport(isEnabled: false, appUUID: uuid)
        transport.handlePacket([2]) // reset request
        transport.handlePacket([3, 2, 19]) // reset complete: receive 2, transmit 19
        XCTAssertEqual(transport.sendWindow, 2)
        transport.handlePacket([2])
        transport.handlePacket([3]) // no windows: our own
        XCTAssertEqual(transport.sendWindow, 4)
    }
}
