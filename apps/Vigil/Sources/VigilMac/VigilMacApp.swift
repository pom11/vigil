import SwiftUI

/// vigil 2.0 scaffold entry point. Deliberately the smallest thing that
/// proves the app target: WindowGroup + one view that reads VigilCore.
@main
struct VigilMacApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
