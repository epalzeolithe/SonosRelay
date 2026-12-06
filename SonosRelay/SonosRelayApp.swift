import SwiftUI

@main
struct SonosRelayApp: App {
    @State private var model: RelayModel

    init() {
        let model = RelayModel()
        _model = State(initialValue: model)
        // Démarrage ici plutôt que dans la fenêtre : l'app peut tourner fenêtre fermée (barre des menus, ouverture à la connexion).
        model.launch()
    }

    var body: some Scene {
        Window("SonosRelay", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 460, minHeight: 400)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            Image(systemName: model.streaming ? "airplayaudio.circle.fill" : "airplayaudio")
        }
    }
}

/// Menu de l'icône de la barre des menus.
private struct MenuBarContent: View {
    @Environment(RelayModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Text(model.statusText)
        if model.streaming, let title = model.title {
            Text([title, model.artist].compactMap(\.self).joined(separator: " — "))
        }
        Divider()
        Button(model.isActive ? "Arrêter le récepteur" : "Démarrer le récepteur") {
            model.isActive ? model.stop() : model.start()
        }
        Toggle("Jouer sur ce Mac", isOn: $model.localPlayback)
        Toggle("Envoyer vers Sonos", isOn: $model.sonosEnabled)
        if model.sonosEnabled, !model.speakers.isEmpty {
            Picker("Groupe Sonos", selection: $model.sonosIP) {
                ForEach(model.speakers) { Text($0.name).tag($0.ip) }
            }
        }
        Divider()
        Toggle("Ouvrir à la connexion", isOn: $model.launchAtLogin)
        Button("Afficher la fenêtre…") {
            openWindow(id: "main")
            NSApp.activate()
        }
        .keyboardShortcut("o")
        Divider()
        Button("Quitter SonosRelay") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
