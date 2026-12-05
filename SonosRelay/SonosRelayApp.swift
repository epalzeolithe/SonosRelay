import SwiftUI

@main
struct SonosRelayApp: App {
    @State private var model = RelayModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .frame(minWidth: 460, minHeight: 600)
        }
        .windowResizability(.contentSize)
    }
}
