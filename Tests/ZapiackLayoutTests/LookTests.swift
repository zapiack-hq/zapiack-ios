import XCTest
import ZapiackLayout

final class LookTests: XCTestCase {
    func testReadsLooksAndExtraLinesAndDropsWhatCannotBeDrawn() {
        let looks = ZapiackLook.parse(##"{"t":{"s":18,"c":"#FFFFFF","w":"bold"},"x0":{"s":99,"c":"red","a":"center"},"i":{"r":"circle"}}"##)
        XCTAssertEqual(looks["t"], ZapiackLook(size: 18, color: "#FFFFFF", weight: "bold"))
        XCTAssertEqual(looks["x0"], ZapiackLook(align: "center"))
        XCTAssertEqual(looks["i"]?.shape, "circle")
        XCTAssertEqual(ZapiackLook.texts(#"["Weekly check-in"]"#), ["Weekly check-in"])
        XCTAssertEqual(ZapiackLook.parse("not json"), [:])
        XCTAssertEqual(ZapiackLook.symbol(for: "phone-off"), "phone.down.fill")
    }
}
