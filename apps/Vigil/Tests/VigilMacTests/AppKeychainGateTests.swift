import Security
import XCTest

/// The 2.3 acceptance gate: the VigilMac binary, signed with a real
/// identity, can store and read back ITS OWN item in its OWN keychain.
///
/// Why this test exists (2.0b spike, docs/spikes/2026-12-14-keychain-sandbox.md):
/// an ad-hoc-signed sandboxed app gets `-60005` on every `SecItemAdd`, and a
/// sandboxed app reading the CLI's items gets a silent `-25300`. The import
/// flow (option C) — the app owning its own items — only works if the app's
/// own write works, so that write is a gate, tested here, not assumed.
///
/// Scope, exactly as the spike scoped it:
///   * THIS test writes and reads one item of its own, then deletes it.
///     It never reads the CLI's items (service `io.github.pom11.vigil`) —
///     a cross-identity read is the thing the spike proved silently wrong.
///   * It NEVER changes the default keychain or the keychain search list,
///     not even temporarily.
///
/// Opt-in, because CI has no signing identity (the app-build job builds
/// with `CODE_SIGNING_ALLOWED=NO`, and GitHub-hosted macOS runners have no
/// development identity at all): without the gate on — the
/// `VIGIL_APP_KEYCHAIN_TESTS=1` environment variable or a
/// `~/.vigil-app-keychain-gate` marker file — this test SKIPS, so CI stays
/// green without pretending the gate ran.
///
/// How to run it locally (needs one real development identity):
///
///   cd apps/Vigil
///   xcodegen generate --spec project.yml
///   touch ~/.vigil-app-keychain-gate
///   xcodebuild test \
///     -project Vigil.xcodeproj -scheme VigilMac \
///     -destination 'platform=macOS' \
///     -only-testing:VigilMacTests/AppKeychainGateTests \
///     -derivedDataPath build/DerivedData \
///     CODE_SIGN_IDENTITY="Apple Development" \
///     DEVELOPMENT_TEAM=<your-team-id> \
///     CODE_SIGN_STYLE=Automatic
///   rm ~/.vigil-app-keychain-gate   # so the next plain run skips again
///
/// Verify the host actually got signed (`codesign -dvv
/// build/DerivedData/Build/Products/Debug/VigilMac.app` shows a real
/// Authority, not "Signature=adhoc") — an unsigned or ad-hoc build fails
/// this gate with -60005/-50, which is exactly the point of it.
final class AppKeychainGateTests: XCTestCase {
    /// The app's self-test service — deliberately NOT the CLI's
    /// `io.github.pom11.vigil`: this gate proves app-owned writes, and an
    /// item here can never collide with, or impersonate, a CLI item.
    private static let service = "io.github.pom11.vigil.mac.selftest"
    /// Fixed synthetic account (the 1.2 pattern): stable so cleanup is
    /// provable, while the stored VALUE is random per run.
    private static let account = "selftest-1"

    /// The gate file lives in the invoking user's home so the shell that
    /// runs xcodebuild and the app process share one signal without any
    /// inherited state: a macOS hosted test inherits NEITHER the shell's
    /// environment NOR extra argv (both measured on Xcode 27.2 — exported
    /// vars do not reach the test process, and `-- arg` after the xcodebuild
    /// actions is rejected as an "unknown build action").
    private var gateFileURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".vigil-app-keychain-gate")
    }

    private var gateOn: Bool {
        ProcessInfo.processInfo.environment["VIGIL_APP_KEYCHAIN_TESTS"] == "1"
            || FileManager.default.fileExists(atPath: gateFileURL.path)
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func testAppWritesReadsAndDeletesItsOwnItem() throws {
        // An opt-out is honest only if it says what it is: a skip, not a
        // silent pass. CI shows "skipped" for this test by design.
        try XCTSkipUnless(gateOn,
                          "gated: run with VIGIL_APP_KEYCHAIN_TESTS=1 against a build signed "
                          + "with a real development identity (see this file's header)")

        // A random value per run: never a real credential, and never
        // re-sent anywhere. Compared only by the assertions below, and
        // never interpolated into a message (credential-hygiene pattern:
        // XCTAssert(lhs == rhs, reason-without-values), never XCTAssertEqual
        // on secret-shaped values).
        let value = Data("selftest-\(UUID().uuidString)".utf8)
        var add = baseQuery()
        add[kSecValueData as String] = value

        // Leftover from an earlier crashed run first, so the add below is
        // deterministic. This only ever names the two constants above.
        let cleanup = SecItemDelete(baseQuery() as CFDictionary)
        XCTAssertTrue(cleanup == errSecSuccess || cleanup == errSecItemNotFound,
                      "unexpected OSStatus \(cleanup) on pre-clean")

        // 1. Write — the thing 2.0b could only disprove (ad-hoc: -60005).
        let insert = SecItemAdd(add as CFDictionary, nil)
        XCTAssertEqual(insert, errSecSuccess,
                       "the app binary could not store its own item — is this build signed with a real identity?")

        // 2. Read back, same identity, same process.
        var read = baseQuery()
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let copy = SecItemCopyMatching(read as CFDictionary, &item)
        XCTAssertEqual(copy, errSecSuccess, "own item not readable after own write")
        XCTAssert((item as? Data) == value, "read-back did not match what was written")

        // 3. Delete, then prove absence — the item leaves no residue on
        // the operator's machine.
        let delete = SecItemDelete(baseQuery() as CFDictionary)
        XCTAssertEqual(delete, errSecSuccess, "own item could not be deleted")
        let after = SecItemCopyMatching(read as CFDictionary, &item)
        XCTAssertEqual(after, errSecItemNotFound,
                       "the item survived its own delete (got \(after))")
    }
}
