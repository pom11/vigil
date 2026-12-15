import Foundation
import VigilCore

/// A stand-in profile for the 2.4b wiring, and an honest lie-free one:
/// the real profile of a tile comes from a probe (`RTSPProbe` ->
/// `ProbedChannel`), and the app has no probe path yet — that is 2.5's
/// selection work, not this card's. It is provably inert today because
/// the build's only `TileStreaming` is `UnwiredTileStreaming`, which
/// throws before reading anything: no request, no URL, no socket is
/// ever built from these fields. When real streaming wires up, the
/// profile arrives with the selection UI and this constant dies.
enum TilePlaceholderProfile {
    static let value = StreamProfile(
        id: "1", role: .sub, codec: "h264", width: 640, height: 360, fps: 15
    )
}

/// The app's tile factory: one `TileViewModel` per configured device,
/// created on first selection, kept for the window's lifetime.
///
/// Deliberately NOT `@Observable`: it holds no state the UI must
/// re-render on. Each tile is its own observed model; a dictionary
/// mutation observed here would re-render the detail pane on every
/// first-open, for nothing.
///
/// The two production dependencies of THIS build are named at their
/// construction, in one visible place: `UnwiredTileStreaming` (start
/// throws the gap sentence — no session exists until the
/// `VigilStream` product links) and `WaitingDecodeConsumer` (first
/// sample reports the decode gap). Both are designed states, both
/// surface as chip sentences, and swapping either for its real
/// implementation changes nothing in this file's callers.
///
/// Stop discipline: `end()` is the user's Stop button. Switching
/// selection does NOT stop a tile — today nothing is dialable, and
/// killing a live session on a sidebar click would be a policy card
/// of its own (window-close teardown lands with the real wiring).
@MainActor
final class TileRuntime {
    private var tiles: [String: TileViewModel] = [:]

    private let streaming = UnwiredTileStreaming()

    /// The tile for `device`, created on first call. `secrets` is
    /// `DeviceListModel.secrets` — the app's own store, passed through
    /// unchanged so the import flow and a future hub see one identity.
    func tile(for device: DeviceConfig, secrets: any SecretStore) -> TileViewModel {
        if let existing = tiles[device.id] { return existing }
        let credentials = CredentialImportModel(deviceId: device.id, store: secrets)
        let tile = TileViewModel(
            device: device,
            profile: TilePlaceholderProfile.value,
            credentials: credentials,
            streaming: streaming,
            makeConsumer: { WaitingDecodeConsumer() }
        )
        tiles[device.id] = tile
        return tile
    }
}
