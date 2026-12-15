import SwiftUI
import VigilCore

/// vigil 2.3 entry point: the WindowGroup shell over the device sidebar.
///
/// The two dependencies the 2.0b spike made explicit are wired HERE, in one
/// visible place, and nowhere else:
///
///   * the config file — `VigilConfig.defaultURL`, the same location the CLI
///     reads (overridable with `VIGIL_CONFIG`, which is how a test drives a
///     path it wrote itself);
///   * the secret store — a `KeychainSecretStore` handed to the view model
///     for 2.4's import flow to use. 2.3 never calls it: the app stores and
///     reads only its OWN Keychain items (2.0b option C — a sandboxed app
///     cannot see the CLI's, silently).
@main
struct VigilMacApp: App {
    @State private var model = DeviceListModel(
        configURL: VigilConfig.defaultURL,
        secrets: KeychainSecretStore()
    )
    /// 2.4b's third dependency, wired here for the same reason as the
    /// other two: one visible place. It builds each device's
    /// `TileViewModel` lazily, on first selection (see `TileRuntime`).
    @State private var tiles = TileRuntime()

    var body: some Scene {
        WindowGroup {
            DeviceListView(model: model, tiles: tiles)
        }
    }
}
