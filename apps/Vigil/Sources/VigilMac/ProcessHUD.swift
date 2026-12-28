import Foundation
import MachO
import Observation
import SwiftUI

// 2.5C item 7 — the wall's HUD, honestly scoped.
//
// CPU: this process's own, from public Mach API only
// (`task_threads` + `thread_info(THREAD_BASIC_INFO)` + `mach_timebase_info`).
// GPU: DELIBERATELY ABSENT, not an estimate. There is no public API
// that attributes GPU time to a calling process — IOKit's
// `IOAccelerator` registry publishes DEVICE-WIDE performance statistics
// only, and a device-wide number charged to "your wall" would be an
// invented per-process estimate wearing its clothes. The card's rule
// stands: no public API, no GPU word on screen.

/// The raw sample: total CPU seconds (user + system) burned by every
/// thread of THIS process, wall-relevant since the watchdog never
/// trusts a clock the user can drag — this is monotonic by nature
/// (CPU time only ever grows).
enum ProcessCPU {
    /// Seconds across all live threads, or nil only when the kernel
    /// refuses the task/thread query. Never an estimate: a failed read
    /// is no reading.
    nonisolated static func totalSeconds() -> TimeInterval? {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS,
              let threads else { return nil }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: threads),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var totalTicks: Double = 0
        for index in 0..<Int(count) {
            var info = thread_basic_info()
            var infoCount = mach_msg_type_number_t(THREAD_BASIC_INFO_COUNT)
            let status = withUnsafeMutablePointer(to: &info) { raw in
                raw.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { ints in
                    thread_info(threads[index], thread_info_flavor_t(THREAD_BASIC_INFO),
                                ints, &infoCount)
                }
            }
            guard status == KERN_SUCCESS else { continue }   // a thread that vanished says nothing
            totalTicks += Double(info.user_time.seconds) * 1_000_000_000
                + Double(info.user_time.microseconds) * 1_000
                + Double(info.system_time.seconds) * 1_000_000_000
                + Double(info.system_time.microseconds) * 1_000
        }
        // thread_basic_info times are already absolute (seconds +
        // microseconds), no mach_timebase conversion needed — the
        // time_value struct spells its own unit.
        return totalTicks / 1_000_000_000
    }
}

/// The HUD's whole model: one number, refreshed once per window.
///
/// Percent of ONE core, the Activity-Monitor convention — a wall
/// streaming four decoders across eight threads may honestly read
/// over 100%, and that is the truth, not a bug to clamp away.
@MainActor
@Observable
final class HUDModel {
    private(set) var cpuPercent: Double?
    /// 2 s, the card's window. One sample per window, never a poll storm.
    let windowSeconds: TimeInterval

    private let sample: @Sendable () -> TimeInterval?
    private var previous: TimeInterval?
    private var task: Task<Void, Never>?

    init(windowSeconds: TimeInterval = 2.0,
         sample: @escaping @Sendable () -> TimeInterval? = ProcessCPU.totalSeconds) {
        self.windowSeconds = windowSeconds
        self.sample = sample
    }

    func start() {
        guard task == nil else { return }
        previous = sample()          // the window starts from a real baseline
        let window = windowSeconds
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.tick()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// One window's verdict: the CPU delta over the window, percent of
    /// one core. A failed sample leaves the LAST honest number —
    /// stale-but-true beats fresh-but-invented.
    func tick() {
        let now = sample()
        defer { previous = now }
        guard let now, let previous else { return }
        cpuPercent = max(0, (now - previous) / windowSeconds * 100)
    }
}

/// The number itself: bottom-right, unobtrusive, empty until the first
/// window has an answer.
struct ProcessHUDView: View {
    let hud: HUDModel

    var body: some View {
        Group {
            if let cpu = hud.cpuPercent {
                Text(String(format: "cpu %.0f%%", cpu))
            }
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(6)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 6))
        .padding(10)
        .accessibilityIdentifier("wallHUD")
    }
}
