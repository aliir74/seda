import SwiftUI
import SedaCore

@main
struct SedaApp: App {
    var body: some Scene {
        MenuBarExtra("Seda", systemImage: "waveform.circle") {
            Text("Seda")
                .padding()
        }
    }
}
