import Foundation
import Observation
import ServiceManagement

/// État de l'application : découverte des groupes Sonos et un `GroupRelay` par groupe.
@Observable
final class RelayModel {
    struct LogEntry: Identifiable { let id = UUID(); let date = Date(); let text: String }

    // Réglages persistés
    var autoStart: Bool { didSet { save(autoStart, "autoStart") } }
    var logExpanded: Bool { didSet { save(logExpanded, "logExpanded") } }
    /// Page web de contrôle sur le réseau local.
    var webEnabled: Bool { didSet { save(webEnabled, "webEnabled"); webEnabled ? startWeb() : web.stop() } }

    /// Ouverture automatique à la connexion (élément d'ouverture géré par macOS).
    var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                append("Ouverture à la connexion : \(error.localizedDescription)")
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    // État
    private(set) var groups: [GroupRelay] = []
    private(set) var serviceOn = false
    private(set) var isScanning = false
    var log: [LogEntry] = []

    let webPort: UInt16 = 7200
    private let web = WebControlServer()
    private let launchDate = Date()
    private var started = false
    private var discoveryTask: Task<Void, Never>?
    /// Nombre de redécouvertes consécutives où un groupe était absent (évite de retirer un groupe sur un raté réseau).
    private var misses: [String: Int] = [:]

    var isActive: Bool { serviceOn }
    var streaming: Bool { groups.contains(where: \.streaming) }
    /// Groupe dont on affiche la lecture : le premier qui reçoit de l'audio.
    var nowPlaying: GroupRelay? { groups.first(where: \.streaming) }
    /// Groupe qui attend la saisie d'un code d'appairage.
    var pairingGroup: GroupRelay? { groups.first { $0.pairingPIN != nil } }
    var pairingPIN: String? { pairingGroup?.pairingPIN }

    var statusText: String {
        guard serviceOn else { return "Arrêté" }
        if groups.isEmpty { return isScanning ? "Recherche des groupes Sonos…" : "Aucun groupe Sonos trouvé" }
        let playing = groups.filter(\.streaming).count
        if playing > 0 { return "Lecture sur \(playing) groupe\(playing > 1 ? "s" : "")" }
        return "\(groups.count) groupe\(groups.count > 1 ? "s" : "") visible\(groups.count > 1 ? "s" : "")"
    }

    init() {
        let d = UserDefaults.standard
        autoStart = d.object(forKey: "autoStart") as? Bool ?? true
        logExpanded = d.bool(forKey: "logExpanded")
        webEnabled = d.object(forKey: "webEnabled") as? Bool ?? true
    }

    /// Démarrage automatique au lancement (appelé une fois).
    func launch() {
        guard !started else { return }
        started = true
        if webEnabled { startWeb() }
        if autoStart { start() }
    }

    func start() {
        guard !serviceOn else { return }
        serviceOn = true
        groups.forEach { $0.start() }
        // Redécouverte régulière : groupes créés, dissous ou renommés depuis l'app Sonos.
        discoveryTask = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    func stop() {
        serviceOn = false
        discoveryTask?.cancel(); discoveryTask = nil
        groups.forEach { $0.stop() }
        append("Service arrêté")
    }

    /// Avant de quitter : arrête Sonos là où il joue encore nos flux, puis les récepteurs.
    func stopForQuit() async {
        serviceOn = false
        discoveryTask?.cancel()
        for g in groups { await g.stopForQuit() }
    }

    func scan() { Task { await refresh() } }

    private func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        reconcile(await SonosClient.discover())
    }

    /// Crée un relais pour chaque nouveau groupe (démarré aussitôt), met à jour les existants, retire les disparus.
    private func reconcile(_ found: [SonosSpeaker]) {
        guard !found.isEmpty else { return } // découverte ratée : on garde l'existant
        let before = groups.count
        var seen = Set<String>()
        for sp in found {
            seen.insert(sp.id)
            misses[sp.id] = nil
            if let g = groups.first(where: { $0.id == sp.id }) {
                g.update(from: sp)
            } else {
                let g = GroupRelay(speaker: sp, slot: allocateSlot(sp.id), model: self)
                groups.append(g)
                append("Groupe Sonos « \(sp.name) » : relais sur le port \(g.port)")
                if serviceOn { g.start() }
            }
        }
        for g in groups where !seen.contains(g.id) && !g.streaming {
            misses[g.id, default: 0] += 1
            if misses[g.id]! >= 2 {
                g.stop()
                groups.removeAll { $0 === g }
                misses[g.id] = nil
                append("Groupe Sonos « \(g.name) » disparu : relais retiré")
            }
        }
        groups.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if groups.count != before { append("\(groups.count) groupe(s) Sonos") }
    }

    /// Emplacement de ports du groupe : mémorisé d'une exécution à l'autre pour garder les mêmes ports.
    private func allocateSlot(_ id: String) -> Int {
        var map = UserDefaults.standard.dictionary(forKey: "groupSlots") as? [String: Int] ?? [:]
        let used = Set(groups.map(\.slot))
        if let s = map[id], !used.contains(s) { return s }
        var s = 0
        while used.contains(s) { s += 1 }
        map[id] = s
        UserDefaults.standard.set(map, forKey: "groupSlots")
        return s
    }

    func append(_ text: String) {
        NSLog("[SonosRelay] %@", text)
        log.insert(LogEntry(text: text), at: 0)
        if log.count > 200 { log.removeLast() }
    }

    private func save(_ v: Any, _ key: String) { UserDefaults.standard.set(v, forKey: key) }

    // MARK: Page web

    /// Adresse de la page de contrôle, pour l'afficher dans l'app.
    var webURL: String { "http://\(ProcessInfo.processInfo.hostName):\(webPort)" }

    private func startWeb() {
        web.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
        web.handler = { [weak self] r in await self?.handleWeb(r) ?? .text("Indisponible", status: 503) }
        web.start(port: webPort)
    }

    private func handleWeb(_ r: WebControlServer.Request) -> WebControlServer.Response {
        switch (r.method, r.path) {
        case ("GET", "/"), ("HEAD", "/"):
            return .init(type: "text/html; charset=utf-8", body: Data(WebPage.html.utf8))
        case ("GET", "/api/status"), ("HEAD", "/api/status"):
            return .json(webStatus())
        case ("GET", "/api/artwork"):
            let id = r.query["id"]
            guard let a = groups.first(where: { $0.id == id })?.artwork else { return .text("Pas de pochette", status: 404) }
            return .init(type: a.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", body: a)
        case ("POST", "/api/command"):
            // Anti-CSRF : une page d'un autre site ne peut pas envoyer du JSON sans autorisation préalable (CORS).
            guard r.headers["content-type"]?.hasPrefix("application/json") == true else { return .text("JSON requis", status: 415) }
            if let o = r.headers["origin"], URL(string: o)?.host != r.headers["host"]?.split(separator: ":").first.map(String.init) {
                return .text("Origine refusée", status: 403)
            }
            guard let c = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any], let action = c["action"] as? String else {
                return .text("Commande invalide", status: 400)
            }
            return runCommand(action, c) ? .json(["ok": true]) : .text("Commande refusée", status: 400)
        default:
            return .text("Introuvable", status: 404)
        }
    }

    private func runCommand(_ action: String, _ c: [String: Any]) -> Bool {
        switch action {
        case "start": start()
        case "stop": stop()
        case "scan": scan()
        case "protocol":
            guard let v = c["value"] as? Int, let mode = GroupRelay.Mode(rawValue: v), let g = groups.first(where: { $0.id == c["id"] as? String }) else { return false }
            g.mode = mode
        case "control":
            let cmds: [String: DACPRemote.Command] = ["playpause": .playPause, "next": .next, "previous": .previous]
            guard let v = c["value"] as? String, let cmd = cmds[v], let g = groups.first(where: { $0.id == c["id"] as? String }), g.canControl else { return false }
            g.control(cmd)
        case "volume":
            guard let v = c["value"] as? Int, let g = groups.first(where: { $0.id == c["id"] as? String }) else { return false }
            g.setVolume(v)
        default: return false
        }
        return true
    }

    private func webStatus() -> [String: Any] {
        let now = Date()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        func state(_ s: GroupRelay.State) -> String {
            switch s { case .stopped: "stopped"; case .starting: "starting"; case .running: "running"; case .failed: "failed" }
        }
        let list: [[String: Any]] = groups.map { g in
            var d: [String: Any] = [
                "id": g.id, "name": g.name, "receiverName": g.receiverName, "port": g.port, "mode": g.mode.rawValue,
                "state": state(g.state), "status": g.statusText, "streaming": g.streaming, "sonosStatus": g.sonosStatus,
                "relayFormat": g.relayFormat, "sessions": g.sessionCount,
            ]
            if let v = g.volume { d["volume"] = v }
            d["canControl"] = g.canControl
            d["playing"] = g.isPlaying
            if g.streaming {
                d["client"] = g.clientName
                if let v = g.title { d["title"] = v }
                if let v = g.artist { d["artist"] = v }
                if let v = g.album { d["album"] = v }
                if let v = g.elapsed(at: now) { d["elapsed"] = v }
                if let v = g.duration { d["duration"] = v }
                if let v = g.artwork { d["artwork"] = v.count }
                if let v = g.sessionStart { d["sessionSeconds"] = now.timeIntervalSince(v) }
                d["delivered"] = g.deliveredSeconds
            }
            return d
        }
        return [
            "status": statusText, "active": isActive, "scanning": isScanning, "groups": list,
            "uptime": now.timeIntervalSince(launchDate), "build": BuildInfo.summary,
            "log": log.prefix(60).map { ["time": f.string(from: $0.date), "text": $0.text] },
        ]
    }
}
