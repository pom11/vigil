import Foundation

/// Per-device memory of "this credential was rejected by a fresh challenge".
///
/// The invariant this type exists for (the project's one hard one): a
/// Hikvision or Axis account locks after a handful of failed logins, so a
/// client that re-sends a credential a fresh challenge already rejected is
/// destructive, not slow. Once a device is marked, every later request for
/// it must fail here, BEFORE a socket is opened. `clear` is the only way
/// back, and it is explicit: never an implicit retry, never a "maybe it was
/// transient".
///
/// Process-wide by design (`shared`): the lockout budget belongs to the
/// device, not to one client instance, so every client in the process must
/// consult the same guard. Tests construct their own.
public actor LockoutGuard {
    public static let shared = LockoutGuard()

    private var rejected: Set<String> = []

    public init() {}

    /// True once `markRejected` has run for this device and no `clear` since.
    public func isRejected(_ deviceId: String) -> Bool {
        rejected.contains(deviceId)
    }

    /// Refuse all future requests for this device until `clear`.
    public func markRejected(_ deviceId: String) {
        rejected.insert(deviceId)
    }

    /// The one, explicit way to allow requests for this device again.
    public func clear(_ deviceId: String) {
        rejected.remove(deviceId)
    }
}
