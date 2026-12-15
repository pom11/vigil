import SwiftUI
import VigilCore

/// The 2.3 shell: a split view whose sidebar lists the configured devices.
///
/// Read-only by construction: there is no add/edit/delete control anywhere
/// in this file, no row context menu, no button that starts anything. The
/// sidebar answers "what is configured", the same question `vigil device ls`
/// answers, from the same reader.
struct DeviceListView: View {
    @State private var selection: String?
    @Bindable var model: DeviceListModel
    /// The per-device tile factory, owned by the app entry point. The
    /// sidebar stays read-only as long as it renders this at most once
    /// per selected device — creating a view model dials nothing
    /// (`TileRuntime`).
    let tiles: TileRuntime

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .task {
            // One read per window appearance; a reload failure is shown,
            // never retried — a bad config is fixed in the file, not by
            // re-reading it harder.
            model.reload()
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
