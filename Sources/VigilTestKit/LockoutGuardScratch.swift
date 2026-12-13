import Foundation
import VigilCore

extension LockoutGuard {
    /// A guard whose state file lives in a FRESH UNIQUE temp dir — one per
    /// call, so no two tests can ever see each other's rejections.
    ///
    /// REQUIRED in every test. A guard constructed without a `fileURL`
    /// resolves, at first use, to the operator's real `vigil/lockout.json`
    /// (beside the config file). A test that ends in a rejected credential
    /// then writes a REAL device id to that file, and every later run on
    /// that machine refuses before the socket. CI stays green precisely
    /// because a runner starts empty — the defect only bites the
    /// developer's box, which is why `scripts/hygiene.sh` fails any test
    /// file that constructs the default guard directly.
    ///
    /// Tests that must exercise the DEFAULT resolution itself (the
    /// two-process proof) pass `LockoutGuard.defaultFileURL` explicitly,
    /// under a `VIGIL_CONFIG` pinned to a temp dir — never a bare default.
    public static func scratch() -> LockoutGuard {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-lockout-\(UUID().uuidString)", isDirectory: true)
        // Created up front, before callers register their removal defer: a
        // defer targeting a directory a LATER step creates fails (the
        // LockoutGuardTests guardFile precedent). write() recreates and
        // reports honestly if the dir is ever gone.
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return LockoutGuard(fileURL: dir.appendingPathComponent("lockout.json"))
    }
}
