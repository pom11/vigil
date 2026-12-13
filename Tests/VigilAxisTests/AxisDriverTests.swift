import XCTest
@testable import VigilAxis

final class AxisDriverTests: XCTestCase {
    func testProfileIDSplitRoundTrips() {
        let id = makeProfileID(name: "profile_1", camera: 3)
        XCTAssertEqual(id, "profile_1@3")
        XCTAssertEqual(parseProfileID(id)?.name, "profile_1")
        XCTAssertEqual(parseProfileID(id)?.camera, 3)
    }
}
