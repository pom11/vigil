import XCTest
@testable import VigilMac

/// Placeholder so the target exists and the scheme's test action has a
/// target. The real 2.3 coverage lands beside it in the next commit.
final class SmokeTests: XCTestCase {
    func testTargetLoadsHost() {
        // Reaching this line proves the host app launched and the
        // TEST_HOST/BUNDLE_LOADER wiring is real.
        XCTAssertNotNil(Bundle(for: DeviceListModel.self))
    }
}
