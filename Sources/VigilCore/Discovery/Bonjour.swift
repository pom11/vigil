import Foundation
import dnssd

// Task 1.12 — Bonjour / DNS-SD, the mDNS branch of the sweep.
//
// ### Why this file calls C, and what that cost
//
// Network.framework cannot browse mDNS on macOS. Its service-browsing API
// (`NWBrowser.Descriptor.service`, `NWService.Resolver`) does not exist for ANY
// macOS deployment target — measured with `swiftc -target
// arm64-apple-macos14.0 -typecheck`, and again at `15.0`, both rejecting it; it
// ships for iOS/tvOS only. Foundation's `NetService` has no browse either:
// Apple's class exposes publish/resolve/monitor and never the browser
// initializers swift-corelibs-foundation added. What is left, on macOS, is
// Apple's own mDNS C API — `<dns_sd.h>`, imported as the `dnssd` module,
// provided by libSystem, needing no linker flags and no C-shim target. So this
// is not a dependency the card crept in; it is the only door on the platform.
//
// The cost, stated so nobody rediscovers it: a `@convention(c)` function cannot
// capture, so every callback here is a top-level function whose context
// travels as an `Unmanaged` pointer. That is manual lifetime management on a
// path nothing in this suite can exercise — no test can browse without a live
// network, which is exactly why the plan says the live path is exercised BY
// HAND. Two rules keep it survivable:
//
//   - each context pointer's owner is a `let` in the calling frame, so it
//     cannot die while C still holds it, and nothing here retains it; and
//   - the ref is deallocated before that frame exits, which is what guarantees
//     C never calls back into freed memory.
//
// Same two prohibitions as the UDP probes: a DNS-SD query carries no
// credential — there is no such parameter to pass one — and nothing here
// writes.

/// mDNS browsing, as vigil reads it.
public enum Bonjour {
    /// The service types worth asking about, and only these.
    ///
    /// Deliberately narrow, because a browse is a broadcast: browsing
    /// `_http._tcp` across a site returns printers, NAS boxes and smart
    /// speakers by the dozen, and a discovery command that drowns an operator
    /// in printers is worse than one that shows them nothing — they start
    /// skimming, and a camera in that list is then missed. Camera-specific
    /// types first; the generic one is kept because a camera with no
    /// camera-specific advertisement is precisely the device discovery exists
    /// for.
    public static let serviceTypes: [String] = ["_hikvision._tcp", "_rtsp._tcp", "_http._tcp"]

    /// What one browse turn found: an instance NAME, not an address.
    ///
    /// A browse reply carries type and name only. Getting a host out of it is a
    /// second round trip (`resolve`), which is why the browse and the resolve
    /// are separate types rather than one `DiscoveredDevice`.
    struct Instance: Hashable {
        let serviceType: String
        let name: String
        let domain: String
    }

    /// One resolved advertisement, ready to become a row.
    struct Resolved {
        let host: String
        let port: Int?
        let txt: [String: String]
    }

    /// The device a resolved advertisement describes.
    ///
    /// Pure data-in/data-out, split from the C path on purpose: every naming
    /// rule below is testable offline, and a test that wants to assert "the TXT
    /// record's `model=` outranks the instance name" should not have to conjure
    /// a network.
    public static func device(serviceType: String, instance: String,
                              host: String, port: Int?, txt: [String: String]) -> DiscoveredDevice {
        // The TXT record is the only place a camera states its own model in
        // DNS-SD, so it outranks the instance name — which is a human's label
        // for the device and may well say `Front door`.
        let model = value("model", in: txt) ?? value("productnumber", in: txt)
            ?? (instance.isEmpty ? nil : instance)
        let serial = value("serialnumber", in: txt) ?? value("serial", in: txt)

        return DiscoveredDevice(
            vendor: vendor(serviceType: serviceType, txt: txt),
            host: displayHost(host, port: port),
            model: model,
            serial: serial,
            source: .bonjour(serviceType))
    }

    /// The vendor a service type or TXT hint implies, or nil.
    ///
    /// Two narrow rules, both stated, because getting this wrong shows an
    /// operator a vendor they then have to un-configure:
    ///
    ///   - a vendor's OWN service type counts. `_hikvision._tcp` is published
    ///     by Hikvision firmware and by nothing else.
    ///   - a TXT key with the exact expected name, whose VALUE STARTS WITH the
    ///     vendor's name, counts (`manufacturer=Axis Communications`).
    ///
    /// What does NOT count: a substring of an instance name, or a substring of
    /// free TXT text. "AXIS" in a name an operator typed is not a vendor.
    static func vendor(serviceType: String, txt: [String: String]) -> Vendor? {
        if serviceType.lowercased().contains("hikvision") { return .hikvision }
        guard let maker = value("manufacturer", in: txt)?.lowercased() else { return nil }
        if maker.hasPrefix("axis") { return .axis }
        if maker.hasPrefix("hikvision") { return .hikvision }
        return nil
    }

    /// `host:port` for a non-default port, the bare host otherwise.
    ///
    /// 80 and 554 are the HTTP/RTSP defaults the config already assumes, so
    /// repeating them on every row is noise; anything else is the fact the
    /// operator needs in order to add the device.
    static func displayHost(_ host: String, port: Int?) -> String {
        // DNS-SD returns fully-qualified names with a trailing dot. Correct,
        // and not what anyone types into `--host`.
        let bare = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard let port, port != 80, port != 554 else { return bare }
        return "\(bare):\(port)"
    }

    /// Case-insensitive TXT lookup, first non-empty match winning.
    ///
    /// Case-insensitive because TXT keys are inconsistently capitalised in the
    /// field (`Model=` / `model=`); first-wins because a TXT record is an
    /// unordered list.
    static func value(_ key: String, in txt: [String: String]) -> String? {
        for (name, raw) in txt where name.lowercased() == key {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Split a TXT wire format into character strings, on their length prefixes.
    ///
    /// Split out because the framing is the part worth testing on its own: a
    /// truncated trailing string, an embedded zero length, and a length that
    /// overruns the buffer each have to be survivable, since the bytes come
    /// from a device nobody has authenticated to.
    static func split(bytes: [UInt8]) -> [[UInt8]] {
        var strings: [[UInt8]] = []
        var index = 0
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            guard length > 0, index + length <= bytes.count else { break }
            strings.append(Array(bytes[index..<(index + length)]))
            index += length
        }
        return strings
    }

    /// Decode TXT character strings into `key=value` pairs.
    ///
    /// A string with no `=` is dropped, and the FIRST value wins for a repeated
    /// key — "last wins" would make the result depend on responder ordering.
    static func txtRecord(_ strings: [[UInt8]]) -> [String: String] {
        var pairs: [String: String] = [:]
        for string in strings {
            guard let equals = string.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let key = String(decoding: string[..<equals], as: UTF8.self)
            let value = String(decoding: string[string.index(after: equals)...], as: UTF8.self)
            guard !key.isEmpty, pairs[key] == nil else { continue }
            pairs[key] = value
        }
        return pairs
    }
}

// MARK: - The live path
//
// Everything below talks to `mDNSResponder`. It is thin by necessity rather
// than by taste — one browse per service type, a shared deadline, sequential
// resolves — and none of it is reachable from a test, which is stated plainly
// here rather than papered over by a test that does not actually exercise it.

extension Bonjour {
    /// Browse every `serviceTypes` entry, concurrently, and resolve what
    /// answered before the deadline.
    ///
    /// A service not resolved in time is DROPPED, not half-reported: an
    /// instance name with no host behind it is not something an operator can
    /// `vigil device add`, and showing it would ask them to add a name they
    /// cannot verify.
    public static func devices(timeout: Duration) async -> [DiscoveredDevice] {
        await withTaskGroup(of: [DiscoveredDevice].self) { group in
            for serviceType in serviceTypes {
                group.addTask { await sweep(serviceType: serviceType, timeout: timeout) }
            }
            var all: [DiscoveredDevice] = []
            for await partial in group { all.append(contentsOf: partial) }
            return all
        }
    }

    /// One service type, end to end: browse, then resolve each name found.
    ///
    /// Resolves are SEQUENTIAL and share the remaining budget. Firing thirty at
    /// once is a self-inflicted flood of the local responder, from a command
    /// that has already spent the operator's patience.
    static func sweep(serviceType: String, timeout: Duration) async -> [DiscoveredDevice] {
        let deadline = ContinuousClock.now + timeout
        var devices: [DiscoveredDevice] = []
        for instance in browse(serviceType: serviceType, deadline: deadline) {
            guard ContinuousClock.now < deadline else { break }
            guard let resolved = resolve(instance, deadline: deadline) else { continue }
            devices.append(device(serviceType: instance.serviceType, instance: instance.name,
                                  host: resolved.host, port: resolved.port,
                                  txt: resolved.txt))
        }
        return devices
    }

    /// Ask the responder who advertises `serviceType`, until `deadline`.
    static func browse(serviceType: String, deadline: ContinuousClock.Instant) -> [Instance] {
        let context = BrowseContext()
        var ref: DNSServiceRef?
        let status = DNSServiceBrowse(&ref, DNSServiceFlags(), 0, serviceType, "local.",
                                      browseReply,
                                      Unmanaged.passUnretained(context).toOpaque())
        defer { if let ref { DNSServiceRefDeallocate(ref) } }
        guard status == 0, let serviceRef = ref else { return [] }
        drain(ref: serviceRef, deadline: deadline)
        return context.instances
    }

    /// Resolve one instance to the host advertising it, plus port and TXT.
    ///
    /// The TARGET is the answer, not an address: DNS-SD's reply names the
    /// advertising host (`cam-01.local.`), which is what belongs in
    /// `DiscoveredDevice.host`. Resolving an mDNS name to an IP first would add
    /// a second lookup, and a second way to be stale.
    ///
    /// TXT comes back INLINE with the resolve on this platform, which is why
    /// there is no second query here: an earlier draft asked for TXT
    /// separately, spending a round trip and a second callback signature to
    /// re-read bytes the first reply was already holding.
    static func resolve(_ instance: Instance, deadline: ContinuousClock.Instant) -> Resolved? {
        let context = ResolveContext()
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(&ref, DNSServiceFlags(), 0,
                                       instance.name, instance.serviceType, instance.domain,
                                       resolveReply,
                                       Unmanaged.passUnretained(context).toOpaque())
        defer { if let ref { DNSServiceRefDeallocate(ref) } }
        guard status == 0, let serviceRef = ref else { return nil }
        drain(ref: serviceRef, deadline: deadline)
        guard let host = context.hostName else { return nil }
        return Resolved(host: host, port: context.port,
                        txt: txtRecord(split(bytes: context.txtBytes)))
    }

    /// Pump one DNS-SD request until `deadline`.
    ///
    /// A DNS-SD request is driven by reading its own socket fd and handing it to
    /// `DNSServiceProcessResult` — no run loop, no delegate, no thread. The fd
    /// is drained non-blockingly, so a request with nothing to say costs one
    /// syscall per interval rather than a blocked thread.
    private static func drain(ref: DNSServiceRef, deadline: ContinuousClock.Instant) {
        let fd = Int32(DNSServiceRefSockFD(ref))
        guard fd >= 0 else { return }
        let previous = fcntl(fd, F_GETFL, 0)
        if previous >= 0 { _ = fcntl(fd, F_SETFL, previous | O_NONBLOCK) }
        defer { if previous >= 0 { _ = fcntl(fd, F_SETFL, previous) } }

        var scratch = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            // Any non-zero result is the request ending: `kDNSServiceErr_BadParam`
            // and friends. More-coming is NOT signalled here — it is a flag on
            // each callback, which this loop cannot see and does not need to:
            // it keeps pumping until the deadline or a real stop.
            guard DNSServiceProcessResult(ref) == 0 else { return }
            repeat {
                let readCount = scratch.withUnsafeMutableBufferPointer { buffer in
                    read(fd, buffer.baseAddress, buffer.count)
                }
                if readCount <= 0 { break }
            } while true
            usleep(20_000)
        }
    }
}

// MARK: - C callbacks
//
// Top-level functions, because a `@convention(c)` function may not capture.
// Each one's `context` is unretained — owned by the calling frame — so none of
// these may retain it, and none of these may outlive it.

/// Instances seen by one browse.
private final class BrowseContext {
    private var seen: [Bonjour.Instance] = []
    private let lock = NSLock()

    init() {}

    var instances: [Bonjour.Instance] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    func record(serviceType: String, name: String, domain: String) {
        let instance = Bonjour.Instance(serviceType: serviceType, name: name, domain: domain)
        lock.lock()
        defer { lock.unlock() }
        // mDNS re-announces, so the same name arrives repeatedly. One row each.
        if !seen.contains(instance) { seen.append(instance) }
    }
}

/// One browse reply: `(ref, flags, interface, error, serviceName, regtype,
/// replyDomain, context)`.
///
/// The instance keeps `regtype` from the reply rather than the type this browse
/// asked for: a responder answers what it advertises, and recording the answer
/// is the difference between "we asked for `_http._tcp` and got something" and
/// "this device advertises `_http._tcp`".
private func browseReply(_ serviceRef: DNSServiceRef?, _ flags: DNSServiceFlags,
                         _ interfaceIndex: UInt32, _ errorCode: DNSServiceErrorType,
                         _ serviceName: UnsafePointer<CChar>?,
                         _ regtype: UnsafePointer<CChar>?,
                         _ replyDomain: UnsafePointer<CChar>?,
                         _ context: UnsafeMutableRawPointer?) {
    guard errorCode == 0, let context, let serviceName, let regtype, let replyDomain else { return }
    let owner = Unmanaged<BrowseContext>.fromOpaque(context).takeUnretainedValue()
    owner.record(serviceType: String(cString: regtype),
                 name: String(cString: serviceName),
                 domain: String(cString: replyDomain))
}

/// The host, port and TXT from one resolve reply.
private final class ResolveContext {
    private(set) var hostName: String?
    private(set) var port: Int?
    private(set) var txtBytes: [UInt8] = []
    private let lock = NSLock()

    /// First answer wins. `port` arrives in network byte order, per
    /// `dns_sd.h`, so it is swapped here and nowhere else.
    func complete(target: String, port: UInt16, txt: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        guard hostName == nil else { return }
        hostName = target
        self.port = Int(UInt16(bigEndian: port))
        txtBytes = txt
    }
}

/// One resolve reply: `(ref, flags, interface, error, errorString, target,
/// port, txtLength, txtRecord, context)`.
///
/// `errorString` is reserved-and-NULL per the header, so a non-zero
/// `errorCode` alone is the failure signal, and nothing is read from it.
private func resolveReply(_ serviceRef: DNSServiceRef?, _ flags: DNSServiceFlags,
                          _ interfaceIndex: UInt32, _ errorCode: DNSServiceErrorType,
                          _ errorString: UnsafePointer<CChar>?,
                          _ target: UnsafePointer<CChar>?, _ port: UInt16,
                          _ txtLength: UInt16, _ txtRecord: UnsafePointer<UInt8>?,
                          _ context: UnsafeMutableRawPointer?) {
    guard errorCode == 0, let target, let context else { return }
    let owner = Unmanaged<ResolveContext>.fromOpaque(context).takeUnretainedValue()
    // Copied out, not retained: `txtRecord` is C's buffer, valid only for the
    // duration of this callback. That is the one rule of this API that a
    // reference type would have made invisible.
    let txt: [UInt8]
    if txtLength > 0, let txtRecord {
        txt = Array(UnsafeBufferPointer(start: txtRecord, count: Int(txtLength)))
    } else {
        txt = []
    }
    owner.complete(target: String(cString: target), port: port, txt: txt)
}
