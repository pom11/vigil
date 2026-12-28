import Foundation
import Observation
import VigilCore

/// The wall grid's state, with no SwiftUI and no Metal in it.
///
/// Everything the wall decides is decided here, so the card's headless
/// battery drives it directly: arrangement changes, per-cell watch/stop,
/// visibility, window teardown. The view layer adds nothing to these
/// decisions.
///
/// The streaming policy, stated once (`reconcile`):
///
///   * A DEVICE streams iff some cell that is ON SCREEN and WATCHED
///     shows it. "Scrolled out or hidden" stops the session on
///     disappear; shrinking the arrangement hides the dropped cells the
///     same way; `teardown()` (window close) hides everything — the
///     reviewer's 2.5 law: a tile no longer visible, or a closed
///     window, ENDS the session.
///   * Device-level, not cell-level: one device is one `TileViewModel`
///     (the `TileRuntime` identity rule), so a device watched by two
///     cells needs BOTH gone before the session ends — no cell can
///     stop a session another cell still shows.
///   * `begin()`/`end()` are the tile's own idempotent pair; calling
///     them from a reconcile that changes nothing is free.
@MainActor
@Observable
final class WallViewModel {
    /// The selected arrangement. Shrinking HIDES the dropped cells —
    /// their sessions end at once (the policy above, no special case).
    var arrangement: WallArrangement = .one {
        didSet { if arrangement != oldValue { reconcile() } }
    }

    /// Row-major device slots, always the ceiling (4) long so an
    /// arrangement change never loses an assignment — shrinking hides
    /// the tail, widening reveals it again.
    private(set) var slots: [String?] = Array(repeating: nil, count: 4)

    /// Cells the user pressed Watch on. Survives hiding: a cell that
    /// comes back on screen resumes what it was asked to show.
    private(set) var wantsWatch: Set<Int> = []

    /// Cells currently reported OFF screen (onDisappear / hidden).
    /// A cell is visible iff inside the arrangement AND not in here.
    private(set) var hiddenCells: Set<Int> = []

    /// The 2.5 surface pool, owned by the wall: its identity is the
    /// card's reuse assertion (`createdSurfaceCount` + view identity).
    let surfaces = WallSurfacePool()

    private var devicesByID: [String: DeviceConfig] = [:]
    /// The app's tile identity: deviceId -> the one tile for it
    /// (the view passes `TileRuntime.tile(for:secrets:)` behind this).
    private var tiles: [String: TileViewModel] = [:]
    let makeTile: @MainActor (DeviceConfig) -> TileViewModel

    init(makeTile: @escaping @MainActor (DeviceConfig) -> TileViewModel) {
        self.makeTile = makeTile
    }

    /// The configured devices, refreshed from `DeviceListModel`.
    /// Devices that vanished keep their tile until their session ends
    /// — an assignment pointing at a removed device just won't resolve
    /// a fresh tile, and `reconcile` stops wanting it.
    func setDevices(_ devices: [DeviceConfig]) {
        var map: [String: DeviceConfig] = [:]
        for device in devices { map[device.id] = device }
        devicesByID = map
        reconcile()
    }

    func assign(deviceId: String?, to cell: Int) {
        guard slots.indices.contains(cell) else { return }
        slots[cell] = deviceId
        // 2.5C defect 5b: a cell that is BEING WATCHED and gets a
        // device must resolve that device's tile NOW — reconcile only
        // sees resolved tiles, so an assignment that resolved nothing
        // waited on a render pass to ever dial (and headless has none).
        if deviceId != nil, wantsWatch.contains(cell) {
            _ = tile(forCell: cell)
        }
        reconcile()
    }

    func watch(cell: Int) {
        guard arrangement.cells.contains(cell) else { return }
        wantsWatch.insert(cell)
        // Watching a cell means wanting its device's tile NOW — a
        // watch that resolved nothing would wait on a render pass to
        // ever dial (and a headless battery has none).
        _ = tile(forCell: cell)
        reconcile()
    }

    func stopWatch(cell: Int) {
        wantsWatch.remove(cell)
        reconcile()
    }

    /// The onAppear/onDisappear signal: a cell scrolling or hiding
    /// OFF screen ends its session; coming back resumes the cell's
    /// standing Watch request.
    ///
    /// `shownBy` is the arrangement the reporting cell view was built
    /// for. When the arrangement changes, SwiftUI shows the new cell 0
    /// first and removes the old cell 0 afterwards; that late "off
    /// screen" speaks about a view of the previous arrangement and must
    /// not hide the new one.
    func setCell(_ cell: Int, onScreen: Bool, shownBy source: WallArrangement? = nil) {
        if let source, source != arrangement { return }
        if onScreen {
            hiddenCells.remove(cell)
        } else {
            hiddenCells.insert(cell)
        }
        reconcile()
    }

    /// Window close. Every session on the wall ends; nothing is left
    /// "wanted" a redraw for a window that is gone.
    func teardown() {
        wantsWatch.removeAll()
        reconcile()
    }

    /// The tile for a cell's current assignment, resolved on demand —
    /// creation dials nothing (`TileRuntime`), so the view may call it
    /// while rendering.
    func tile(forCell cell: Int) -> TileViewModel? {
        guard let id = slots.indices.contains(cell) ? slots[cell] : nil else { return nil }
        return tile(forDeviceId: id)
    }

    // MARK: - The policy

    /// Device ids shown by at least one VISIBLE, WATCHED cell — and
    /// only while the device is still CONFIGURED. 2.5C defect 5a: the
    /// filter against `devicesByID` is what `setDevices`' comment
    /// promised ("reconcile stops wanting it") and aacc1f5 never did —
    /// a device deleted from the config kept streaming on a wall cell.
    private var wantedDeviceIds: Set<String> {
        var wanted: Set<String> = []
        for cell in arrangement.cells {
            guard !hiddenCells.contains(cell), wantsWatch.contains(cell),
                  let id = slots[cell], devicesByID[id] != nil else { continue }
            wanted.insert(id)
        }
        return wanted
    }

    /// The single policy point. Only tiles already RESOLVED are
    /// considered — an assignment never watched has no tile and
    /// dials nothing, which is how a wall of 4 empty cells costs zero.
    private func reconcile() {
        let wanted = wantedDeviceIds
        for (deviceId, tile) in tiles {
            if wanted.contains(deviceId) {
                if !tile.isWatching { tile.begin() }
            } else if tile.isWatching {
                tile.end()
            }
        }
    }

    /// The tile resolved for a device id, built once per device via the
    /// factory (internal for the headless battery's assertions — it is
    /// the observation point, not a mutation point).
    @MainActor
    func tile(forDeviceId id: String) -> TileViewModel? {
        if let tile = tiles[id] {
            // Re-check freshness ONLY to resolve; the runtime keeps
            // one tile per device, so this never builds a second one.
            return tile
        }
        guard let device = devicesByID[id] else { return nil }
        let tile = makeTile(device)
        tiles[id] = tile
        reconcile()   // a late-resolved tile enters the policy NOW,
                      // so a watch on an unassigned-then-assigned cell
                      // begins without waiting for the next gesture.
        return tile
    }
}
