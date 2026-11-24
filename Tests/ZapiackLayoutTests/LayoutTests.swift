import XCTest
@testable import ZapiackLayout

final class LayoutTests: XCTestCase {
    /// The server's tree for a title over a timer beside a button, with a gap above the button.
    let raw = #"{"d":"c","c":[{"w":4,"e":"t","h":4},{"w":8,"n":{"d":"r","c":[{"w":12,"e":"l0","h":8},{"w":12,"n":{"d":"c","c":[{"w":2,"s":1},{"w":6,"e":"a0","h":6}]}}]}}]}"#

    func testReadsTheTreeAndItsHeight() throws {
        let tree = try XCTUnwrap(ZapiackLayoutNode.parse(raw))
        XCTAssertFalse(tree.row)
        XCTAssertEqual(tree.children.count, 2)
        XCTAssertEqual(tree.rows, 12)
        guard case let .sub(_, row) = tree.children[1] else { return XCTFail("expected a row") }
        XCTAssertTrue(row.row)
    }

    func testDropsReferencesItDoesNotKnow() throws {
        let tree = try XCTUnwrap(ZapiackLayoutNode.parse(#"{"d":"c","c":[{"w":2,"e":"<script>","h":2},{"w":2,"e":"b","h":2},{"w":0,"e":"t"}]}"#))
        XCTAssertEqual(tree.children, [.space(weight: 2), .element(weight: 2, ref: "b", rows: 2)])
        XCTAssertNil(ZapiackLayoutNode.parse("{oops"))
    }

    func testReadsLiveItemsAndWorksOutWhenATimerEnds() {
        let items = ZapiackLiveItem.parse(#"[{"type":"timer","mode":"perUser","source":"30","format":"mmss"},{"type":"counter","value":12,"label":"items"},{"type":"timer","mode":"fixed","source":"2026-11-06T15:23:27.000Z"}]"#)
        XCTAssertEqual(items.count, 3)
        let received = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(items[0].timerEnd(received: received), received.addingTimeInterval(1800))
        XCTAssertEqual(items[1].value, "12")
        XCTAssertNotNil(items[2].timerEnd(received: received))
    }
}
