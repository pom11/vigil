import Foundation
import VigilCore
import VigilStream

/// The app's tile factory: one `TileViewModel` per configured device,
/// created on first selection, kept for the window's lifetime.
///
/// Deliberately NOT `@Observable`: it holds no state the UI must
/// re-render on. Each tile is its own observed model; a dictionary
/// mutation observed here would re-render the detail pane on every
/// first-open, for nothing.
///
/// 2.4c composition: the real three, wired in one visible place and
/// nowhere else —
///   * `StreamHub` (2.1) behind `HubTileStreaming`: one hub for the
///     whole app, built on first tile with the SAME `SecretStore` the
///     import flow writes (one credential identity) and the process
///     `LockoutGuard.shared` — the hub's documented lockout-parity
///     wiring: an app-observed refusal is written where the CLI finds
///     it, and one the CLI wrote stops these dials too;
///   * `RTSPProbePlanProvider` (the probe → `TilePlan` path): a
///     production `RTSPProbe` sweep per Watch, the tile's profile and
///     the decoder's parameter sets both answered by the device, never
///     by a placeholder;
///   * `makeVigilConsumer`: the real 2.2 decoder per plan, decoding
///     into each tile's `DecodedFrameRelay`, drawn by that tile's
///     `TileSurfacePresenter`.
///
/// Stop discipline: `end()` is the user's Stop button. Switching
/// selection does NOT stop a tile — killing a live session on a sidebar
/// click is 2.5's window-close teardown policy card, deliberately not
/// started here.
@MainActor
final class TileRuntime {
    private var tiles: [String: TileViewModel] = [:]

    /// One hub for the app, built on first tile. The store it gets is
    /// the store it keeps — `DeviceListModel.secrets` is a single
    /// identity for the process, and a second one here would be a
    /// second Keychain story.
    private var hub: StreamHub?

    /// 2.5C: the 1.16 ceiling lives HERE — one budget for the one hub,
    /// wrapping every tile's seam. The wall and the detail pane share
    /// this runtime, so they share the ceiling: no surface can dial a
    /// fifth concurrent session the other didn't spend.
    private let budget = WallSessionBudget()
    var sessionBudget: WallSessionBudget { budget }

    /// The tile for `device`, created on first call. `secrets` is
    /// `DeviceListModel.secrets` — the app's own store, passed through
    /// unchanged so the import flow and the hub see one identity.
    func tile(for device: DeviceConfig, secrets: any SecretStore) -> TileViewModel {
        if let existing = tiles[device.id] { return existing }
        let hub: StreamHub
        if let built = self.hub {
            hub = built
        } else {
            // The production source factory: every attempt gets a fresh
            // IPCamKit source, exactly as the CLI's 1.6c wiring does.
            hub = StreamHub(secrets: secrets, lockout: .shared,
                            makeSource: { IPCamKitStreamSource() })
            self.hub = hub
        }
        let credentials = CredentialImportModel(deviceId: device.id, store: secrets)
        let tile = TileViewModel(
            device: device,
            credentials: credentials,
            plans: RTSPProbePlanProvider(secrets: secrets, lockout: .shared),
            streaming: BudgetedTileStreaming(inner: HubTileStreaming(hub: hub),
                                             budget: budget),
            makeConsumer: makeVigilConsumer(plan:frames:)
        )
        tiles[device.id] = tile
        return tile
    }
}
