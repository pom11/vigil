import XCTest

@testable import VigilCore

final class VersionTests: XCTestCase {
    func testVersionIsSemver() {
        let semver = /^\d+\.\d+\.\d+$/
        XCTAssertNotNil(
            Vigil.version.wholeMatch(of: semver),
            "Vigil.version must be major.minor.patch"
        )
    }
}
