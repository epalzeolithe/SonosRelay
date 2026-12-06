import SwiftUI

@main
struct SonosRelayApp: App {
    @State private var model: RelayModel

    init() {
        // Écrire vers un ffmpeg qu'on vient de relancer ne doit pas tuer l'app (erreur EPIPE gérée à la place).
        signal(SIGPIPE, SIG_IGN)
        let model = RelayModel()
        _model = State(initialValue: model)
        // Démarrage ici plutôt que dans la fenêtre : l'app peut tourner fenêtre fermée (barre des menus, ouverture à la connexion).
        model.launch()
        DockIcon.install()
    }

    var body: some Scene {
        Window("SonosRelay", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 640, idealWidth: 660, minHeight: 340, idealHeight: model.logExpanded ? 420 + ContentView.logHeight : 420)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }
    }
}

/// Icône de la barre des menus ; toujours présente, elle rouvre la fenêtre quand un code d'appairage doit être affiché.
private struct MenuBarLabel: View {
    @Environment(RelayModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: model.pairingPIN != nil ? "lock.circle.fill" : model.streaming ? "airplayaudio.circle.fill" : "airplayaudio")
            .onChange(of: model.pairingPIN) { _, pin in
                guard pin != nil else { return }
                DockIcon.showMainWindow(openWindow)
            }
    }
}

/// Menu de l'icône de la barre des menus.
private struct MenuBarContent: View {
    @Environment(RelayModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Text("SonosRelay — build \(BuildInfo.build)")
        Divider()
        if let g = model.pairingGroup, let pin = g.pairingPIN { Text("Code AirPlay (\(g.name)) : \(pin)") }
        Text(model.statusText)
        ForEach(model.groups) { g in
            if g.streaming, let title = g.title {
                Text("\(g.name) : " + [title, g.artist].compactMap(\.self).joined(separator: " — "))
            } else {
                Text("\(g.name) — \(g.statusText)")
            }
        }
        Divider()
        Button(model.isActive ? "Arrêter les récepteurs" : "Démarrer les récepteurs") {
            model.isActive ? model.stop() : model.start()
        }
        Divider()
        Toggle("Ouvrir à la connexion", isOn: $model.launchAtLogin)
        Button("Afficher la fenêtre…") {
            DockIcon.showMainWindow(openWindow)
        }
        .keyboardShortcut("o")
        Divider()
        Button("Quitter") {
            Task {
                await model.stopForQuit()
                NSApp.terminate(nil)
            }
        }
            .keyboardShortcut("q")
    }
}

/// Icône du Dock seulement quand une fenêtre est à l'écran : fenêtre fermée ou réduite, l'app ne vit
/// plus que dans la barre des menus.
@MainActor
enum DockIcon {
    private static var observers: [NSObjectProtocol] = []

    static func install() {
        let nc = NotificationCenter.default
        let shown: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification]
        let hidden: [Notification.Name] = [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification]
        for name in shown + hidden {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { note in
                // Une fenêtre qui se ferme est encore visible pendant la notification : on l'exclut.
                let closing = name == NSWindow.willCloseNotification ? note.object as? NSWindow : nil
                MainActor.assumeIsolated { update(excluding: closing) }
            })
        }
        // Lancement sans fenêtre (ouverture à la connexion) : pas d'icône.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { update(excluding: nil) }
    }

    /// Fenêtres « réelles » (pas celle de l'icône de la barre des menus ni ses menus).
    private static func update(excluding closing: NSWindow?) {
        let visible = NSApp.windows.contains { $0 !== closing && $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    /// Rouvre la fenêtre principale (y compris réduite, devenue invisible sans icône dans le Dock).
    static func showMainWindow(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        if let w = NSApp.windows.first(where: { $0.isMiniaturized && $0.canBecomeMain }) {
            w.deminiaturize(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate()
    }
}
