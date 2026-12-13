import Foundation

/// The lockout file could not be read or parsed. Fail-closed evidence: when
/// this is set, EVERY device is treated as rejected until a human repairs or
/// removes the file. A guard that silently forgot its rejections is exactly
/// the fail-open shape this type exists to prevent — a wrong assumption
/// (here: "an unreadable file means no rejections") with silent nothing.
public enum LockoutStateError: Error, Equatable, Sendable {
    /// The file exists but is not readable bytes.
    case unreadable(String)
    /// The file is readable but not the expected JSON shape.
    case corrupt(String)
}

extension LockoutStateError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unreadable:
            return "the lockout state file exists but cannot be read; every device is refused until it is repaired or removed (see `vigil device unlock`)"
        case .corrupt:
            return "the lockout state file is corrupt; every device is refused until it is repaired or removed (see `vigil device unlock`)"
        }
    }
}

/// One persisted rejection: a device id and when it was marked.
///
/// Deliberately the WHOLE file format. No username, no host, and never a
/// password under any circumstance — the file records that a credential was
/// rejected, which is a fact about the device, not a credential.
public struct LockoutRecord: Codable, Sendable, Equatable {
    public var deviceId: String
    /// Seconds since the Unix epoch when `markRejected` ran. Never used to
    /// expire anything — rejections are cleared by a human, never by a
    /// clock — it is audit metadata only.
    public var rejectedAt: Int

    public init(deviceId: String, rejectedAt: Int) {
        self.deviceId = deviceId
        self.rejectedAt = rejectedAt
    }
}

/// Per-device memory of "this credential was rejected by a fresh challenge",
/// persisted across processes.
///
/// The invariant this type exists for (the project's one hard one): a
/// Hikvision or Axis account locks after a handful of failed logins, so a
/// client that re-sends a credential a fresh challenge already rejected is
/// destructive, not slow. Once a device is marked, every later request for
/// it must fail here, BEFORE a socket is opened. `clear` is the only way
/// back, and it is explicit: never an implicit retry, never a "maybe it was
/// transient", never a timeout — a human decides.
///
/// Process-wide by design (`shared`): the lockout budget belongs to the
/// device, not to one client instance. And because every `vigil` command IS
/// a new process, an in-process set would enforce nothing in the shape the
/// product ships: rejections therefore live in `vigil/lockout.json`, next
/// to the config file (`VigilConfig.defaultURL`'s directory, so
/// `VIGIL_CONFIG` relocates it too). A missing file means no rejections; an
/// unreadable or corrupt file means EVERY device is rejected (fail closed)
/// until a human fixes the file.
public actor LockoutGuard {
    public static let shared = LockoutGuard()

    private let fileURL: URL?
    private var memory: Set<String> = []
    /// The parsed file, loaded lazily before the first decision needs it.
    /// `.failure` here is the fail-closed latch: it is sticky, because a
    /// file that was unreadable a moment ago has not been repaired by
    /// anyone.
    private var loaded: Result<[LockoutRecord], LockoutStateError>?

    /// - Parameter fileURL: the lockout file; `nil` (or absent) resolves to
    ///   `vigil/lockout.json` beside the config file at first use, so
    ///   `VIGIL_CONFIG` relocates it together with the config. Tests pass
    ///   their own path.
    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
    }

    /// Where rejections persist when no path was injected: a sibling of
    /// `VigilConfig.defaultURL` — the config layout's own resolution, never
    /// a recomputed path.
    public static var defaultFileURL: URL {
        VigilConfig.defaultURL
            .deletingLastPathComponent()
            .appendingPathComponent("lockout.json")
    }

    /// True once `markRejected` has run for this device and no `clear`
    /// since — in this process or any earlier one that wrote the file.
    /// A device whose state cannot be read is treated as rejected.
    public func isRejected(_ deviceId: String) -> Bool {
        if memory.contains(deviceId) { return true }
        return (try? load().contains { $0.deviceId == deviceId }) ?? true
    }

    /// The error behind the current fail-closed refusal, if any: `nil`
    /// while the file is readable and parses. Surfaces WHY every device is
    /// being refused.
    public func stateError() -> LockoutStateError? {
        if case .failure(let error)? = loaded { return error }
        do {
            _ = try load()
            return nil
        } catch let error as LockoutStateError {
            return error
        } catch {
            return nil
        }
    }

    /// Refuse all future requests for this device until `clear`, in this
    /// process AND every later one: the rejection is written to the file
    /// before this returns. Throws if the file cannot be written — a
    /// rejection that is only remembered in memory is a rejection the next
    /// `vigil` invocation will not know about, and silence here is exactly
    /// how a guard becomes decorative.
    public func markRejected(_ deviceId: String) throws {
        memory.insert(deviceId)
        var records = try load()
        records.removeAll { $0.deviceId == deviceId }
        records.append(LockoutRecord(deviceId: deviceId,
                                     rejectedAt: Int(Date().timeIntervalSince1970)))
        try write(records)
    }

    /// The one, explicit way to allow requests for this device again — the
    /// call behind `vigil device unlock`, a `device add`, and any password
    /// re-set (1.9 wires those). Clears the fail-closed latch too: repairing
    /// or removing a broken file IS the human decision, so the next load
    /// re-reads from disk instead of trusting the old refusal.
    ///
    /// A corrupt-but-present file cannot have a device removed from it; the
    /// error names the corruption so the operator repairs the file rather
    /// than watching `unlock` do nothing.
    public func clear(_ deviceId: String) throws {
        memory.remove(deviceId)
        var records = try load()
        records.removeAll { $0.deviceId == deviceId }
        try write(records)
    }

    // MARK: - File access

    private func load() throws -> [LockoutRecord] {
        if let loaded { return try loaded.get() }
        let url = fileURL ?? Self.defaultFileURL
        let result: Result<[LockoutRecord], LockoutStateError>
        // ENOENT, not the CocoaError enum: a missing file surfaces with
        // POSIX codes across domains, and an enum match here would
        // mis-classify "never marked anything" as corrupt (fail closed on
        // an empty state — measured: markRejected threw on a fresh dir).
        if !FileManager.default.fileExists(atPath: url.path) {
            result = .success([])          // never marked anything: no file yet
        } else {
            do {
                let data = try Data(contentsOf: url)
                do {
                    result = .success(try JSONDecoder().decode([LockoutRecord].self, from: data))
                } catch {
                    result = .failure(.corrupt(error.localizedDescription))
                }
            } catch {
                // Present-but-unreadable is fail-closed territory, but the
                // cause is recorded so a later repair is re-read (see
                // `clear`), not latched forever.
                result = .failure(.unreadable(error.localizedDescription))
            }
        }
        loaded = result
        return try result.get()
    }

    private func write(_ records: [LockoutRecord]) throws {
        let url = fileURL ?? Self.defaultFileURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(records)
        } catch {
            loaded = nil
            throw LockoutStateError.corrupt(error.localizedDescription)
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            loaded = nil
            throw LockoutStateError.unreadable(error.localizedDescription)
        }
        loaded = .success(records)   // we are the last known-good writer
    }
}
