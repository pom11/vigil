import SwiftUI
import VigilCore

/// The 2.5 wall: a 1/2/4 grid of pooled tile surfaces, per-cell device
/// picker, per-cell Watch/Stop, the session-limit sentence, and the
/// window-close teardown law.
///
/// The view decides nothing: every choice lands on `WallViewModel`,
/// whose `reconcile` is the single policy point (visible-only streaming,
/// device-level session identity, teardown ends everything). What this
/// file adds beyond rendering:
///
///   * the 2.5C cell identity (defect 4): every cell is identified by
///     (arrangement, cell), so an arrangement change can never leave a
///     SwiftUI cell holding the pooled view of the PREVIOUS
///     arrangement — the pool's attach guard is the second wall;
///   * the HUD (`ProcessHUDView`, 2.5C item 7): bottom-right, 2 s CPU
///     window, over the grid's own space, never over a control.
struct WallView: View {
    @Bindable var wall: WallViewModel
    /// The configured devices — the picker's only options, read from
    /// `DeviceListModel` by the shell. Never a device the config
    /// cannot name.
    let devices: [DeviceConfig]

    /// The HUD model lives with the wall: start/stop with its surface.
    @State private var hud = HUDModel()

    var body: some View {
        VStack(spacing: 12) {
            Picker("Arrangement", selection: $wall.arrangement) {
                ForEach(WallArrangement.allCases) { arrangement in
                    Text("\(arrangement.cellCount) screen")
                        .tag(arrangement)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("wallArrangement")

            grid

            Text("the app streams at most \(WallSessionBudget.cardCeiling) "
                 + "sessions at once — stop one before adding another")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("wallSessionLimit")

            Spacer(minLength: 0)
        }
        .padding(12)
        .overlay(alignment: .bottomTrailing) {
            ProcessHUDView(hud: hud)
        }
        .task { hud.start() }
        .onDisappear {
            // 2.5 window-close law, 2.5C item 6: a wall that is gone —
            // window closed, or this pane swapped out — ends its
            // sessions. Nothing stays wanted for a surface nobody sees.
            hud.stop()
            wall.teardown()
        }
    }

    private var grid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12),
                            count: wall.arrangement.columns)
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(wall.arrangement.cells, id: \.self) { cell in
                WallCellView(wall: wall, devices: devices, cell: cell,
                             shownBy: wall.arrangement)
                    // Defect 4's first wall: identity per
                    // (arrangement, cell). No cell view survives an
                    // arrangement change, so no updateNSView of the
                    // old set's view can address the new set.
                    .id("wall-\(wall.arrangement.rawValue)-cell-\(cell)")
            }
        }
    }
}

/// One wall cell: the pooled surface, the device picker, Watch/Stop.
private struct WallCellView: View {
    let wall: WallViewModel
    let devices: [DeviceConfig]
    let cell: Int
    /// The arrangement this cell view was built for, fixed at creation.
    let shownBy: WallArrangement

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topLeading) {
                PooledTileSurface(pool: wall.surfaces,
                                  arrangement: wall.arrangement,
                                  cell: cell,
                                  frames: wall.tile(forCell: cell)?.frames)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("Wall cell \(cell + 1) surface")

                if let tile = wall.tile(forCell: cell) {
                    Text(tile.chip.label)
                        .font(.caption2)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                        .accessibilityLabel("Cell \(cell + 1) status: \(tile.chip.label)")
                }
            }

            Picker("Device", selection: deviceSelection) {
                Text("— empty —").tag(String?.none)
                ForEach(devices, id: \.id) { device in
                    Text(device.name?.isEmpty == false ? device.name! : device.id)
                        .tag(String?.some(device.id))
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("wallCell\(cell)Device")

            HStack {
                Spacer()
                if wall.wantsWatch.contains(cell) {
                    Button("Stop") { wall.stopWatch(cell: cell) }
                        .accessibilityIdentifier("wallCell\(cell)Stop")
                } else {
                    Button("Watch") { wall.watch(cell: cell) }
                        .disabled(wall.slots[cell] == nil)
                        .accessibilityIdentifier("wallCell\(cell)Watch")
                }
            }
        }
        .onAppear { wall.setCell(cell, onScreen: true, shownBy: shownBy) }
        .onDisappear {
            // The visible-only law: a cell scrolled or swapped away
            // OFF this arrangement ends its session; the standing
            // Watch resumes when it returns.
            wall.setCell(cell, onScreen: false, shownBy: shownBy)
        }
    }

    /// get: the cell's assignment; set: assign (which resolves the
    /// tile NOW for a watched cell — 2.5C defect 5b made that the
    /// view model's job, so the view still decides nothing).
    private var deviceSelection: Binding<String?> {
        Binding<String?>(
            get: { wall.slots.indices.contains(cell) ? wall.slots[cell] : nil },
            set: { wall.assign(deviceId: $0, to: cell) }
        )
    }
}
