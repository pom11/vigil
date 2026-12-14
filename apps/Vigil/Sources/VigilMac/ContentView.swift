import SwiftUI
import VigilCore

/// Reads `Vigil.version` so the VigilCore link is load-bearing, not
/// decorative: if the package dependency ever breaks, this target stops
/// compiling instead of silently shipping an unlinked binary.
struct ContentView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "video")
                .font(.largeTitle)
            Text("vigil \(Vigil.version)")
                .font(.headline)
            Text("No cameras configured yet.")
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(minWidth: 320, minHeight: 200)
    }
}
