import SwiftUI
import VigilCore

/// The 2.3 shell: a split view whose sidebar lists the configured devices.
///
/// Read-only by construction: there is no add/edit/delete control anywhere
/// in this file, no row context menu, no button that starts anything. The
/// sidebar answers "what is configured", the same question `vigil device ls`
/// answers, from the same reader.
struct DeviceListView: View {
    /// 2.5C: the wall joins the shell. Two panes, one window — the
    /// wall is not a second window pretending to share the sessions;
    /// both panes draw tiles from the SAME `TileRuntime`, and 2.5C
    /// wrapped that runtime's seam in the ONE `WallSessionBudget`, so
    /// the ceiling is app-wide no matter which pane dials.
    enum Pane: String, CaseIterable, Identifiable {
        case devices = "Devices"
        case wall = "Wall"
        var id: String { rawValue }
    }

    @State private var selection: String?
    @State private var pane: Pane = .devices
    @Bindable var model: DeviceListModel
    /// The per-device tile factory, owned by the app entry point. The
    /// sidebar stays read-only as long as it renders this at most once
    /// per selected device — creating a view model dials nothing
    /// (`TileRuntime`).
    let tiles: TileRuntime
    /// The wall's grid state, built here because its tile factory
    /// needs the runtime AND the app's secret store — one visible
    /// wiring place, the 2.3 law.
    @State private var wall: WallViewModel

    init(model: DeviceListModel, tiles: TileRuntime) {
        self._model = Bindable(wrappedValue: model)
        self.tiles = tiles
        self._wall = State(initialValue: WallViewModel(makeTile: { device in
            tiles.tile(for: device, secrets: model.secrets)
        }))
    }

    var body: some View {
        Group {
            switch pane {
            case .devices:
                devicesShell
            case .wall:
                WallView(wall: wall, devices: loadedDevices)
                    .navigationTitle("Wall")
                    .frame(minWidth: 560)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Picker("Pane", selection: $pane) {
                    ForEach(Pane.allCases) { pane in
                        Text(pane.rawValue).tag(pane)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("paneSwitch")
            }
        }
        .task {
            // One read per window appearance; a reload failure is shown,
            // never retried — a bad config is fixed in the file, not by
            // re-reading it harder.
            model.reload()
            wall.setDevices(loadedDevices)
        }
        .onChange(of: model.state) { _, _ in
            // 2.5C defect 5a's supply line: the wall may only want
            // configured devices, so config changes stream through —
            // a deleted device stops streaming, an added one becomes
            // pickable.
            wall.setDevices(loadedDevices)
        }
    }

    /// The config's devices, or none — the wall never sees a device
    /// the reader could not name.
    private var loadedDevices: [DeviceConfig] {
        if case .loaded(let devices) = model.state { return devices }
        return []
    }

    private var devicesShell: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
    }

    @ViewBuilder
    private var sidebar: some View {
        List(selection: $selection) {
            switch model.state {
            case .unloaded:
                Text("Loading…")
                    .foregroundStyle(.secondary)
            case .loaded(let devices) where devices.isEmpty:
                VStack(alignment: .leading, spacing: 6) {
                    Text("No cameras configured yet.")
                    Text("vigil \(Vigil.version) — add one with `vigil device add`.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            case .loaded(let devices):
                ForEach(devices, id: \.id) { device in
                    DeviceRow(device: device).tag(device.id)
                }
            case .failed(let message):
                // The failure lives in the sidebar because it replaces the
                // device list — the operator must not read "no devices"
                // when the truth is "the file would not open".
                Label {
                    Text(message)
                        .font(.callout)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .foregroundStyle(.orange)
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("Devices")
    }

    @ViewBuilder
    private var detail: some View {
        if case .loaded(let devices) = model.state,
           let selected = selection,
           let device = devices.first(where: { $0.id == selected }) {
            DeviceDetailView(
                device: device,
                tile: tiles.tile(for: device, secrets: model.secrets)
            )
        } else {
            Text("Select a device")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One sidebar row: the two facts that tell apart two configured devices.
private struct DeviceRow: View {
    let device: DeviceConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(device.name?.isEmpty == false ? device.name! : device.id)
            // Host as configured, verbatim — the CLI's display rule
            // (`ConfigStore.displayHost` is identity): never an address the
            // operator did not type.
            Text(device.host)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The right pane: the live tile on top, the config facts below.
///
/// What is deliberately absent:
///   * any password — the config form shows none, and the import dialog
///     only ever WRITES one (2.0b: the app owns its items, displays none);
///   * the `tls_pin` hex — the CLI's `ls` reports pinned/unpinned, not the
///     value, and the app keeps that parity.
///
/// The tile pane renders state owned elsewhere (`TileViewModel`,
/// `CredentialImportModel`); it adds no logic, so the 2.3 guarantee for
/// this pane still holds line-by-line: what is on screen is exactly
/// what a tested model says.
private struct DeviceDetailView: View {
    let device: DeviceConfig
    let tile: TileViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            LiveTileView(model: tile)
                .padding()
            Divider()
            config
        }
        .navigationTitle(device.id)
        .frame(minWidth: 420)
    }

    private var config: some View {
        Form {
            LabeledContent("ID", value: device.id)
            LabeledContent("Name", value: device.name ?? "—")
            LabeledContent("Vendor", value: device.vendor.rawValue)
            LabeledContent("Host", value: device.host)
            LabeledContent("HTTP port", value: device.httpPort.map(String.init) ?? "none")
            LabeledContent("RTSP port", value: String(device.rtspPort))
            LabeledContent("Username", value: device.username)
            LabeledContent("TLS", value: tlsText)
        }
        .formStyle(.grouped)
    }

    private var tlsText: String {
        if !device.tls { return "off" }
        return device.tlsPin == nil ? "on (unpinned)" : "on (pinned)"
    }
}
