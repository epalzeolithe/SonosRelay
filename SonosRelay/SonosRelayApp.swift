import SwiftUI

@main
struct SonosRelayApp: App {
    @State private var server = AirPlayAdvertiser()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(server)
                .frame(minWidth: 460, minHeight: 520)
        }
        .windowResizability(.contentSize)
    }
}
