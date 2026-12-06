import Foundation
import Observation
import ServiceManagement

/// État de l'application et orchestration : récepteur AirPlay → lecture locale et/ou relais Sonos.
@Observable
final class RelayModel {
    enum State: Equatable { case stopped, starting, running, failed(String) }

    struct LogEntry: Identifiable { let id = UUID(); let date = Date(); let text: String }

    // Réglages persistés
    var name: String { didSet { save(name, "name") } }
    var autoStart: Bool { didSet { save(autoStart, "autoStart") } }
    var localPlayback: Bool { didSet { save(localPlayback, "localPlayback"); engine.local.isEnabled = localPlayback } }
    var sonosEnabled: Bool { didSet { save(sonosEnabled, "sonosEnabled"); engine.relay.isEnabled = sonosEnabled } }
    var sonosIP: String { didSet { save(sonosIP, "sonosIP") } }
    var logExpanded: Bool { didSet { save(logExpanded, "logExpanded") } }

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
    var state: State = .stopped
    var streaming = false
    var clientName = ""
    var title: String?
    var artist: String?
    var album: String?
    var artwork: Data?
    var sonosStatus = ""
    var speakers: [SonosSpeaker] = []
    var isScanning = false
    var log: [LogEntry] = []

    let deviceID: String
    let port: UInt16 = 7100
    fileprivate let engine = Engine()
    private var started = false
    /// Coordinateur effectivement utilisé pour la session en cours (le groupe a pu changer depuis le choix).
    private var playingIP: String?

    var isActive: Bool { state == .running || state == .starting }

    var statusText: String {
        if streaming { return "Reçoit de \(clientName)" }
        switch state {
        case .stopped: return "Arrêté"
        case .starting: return "Démarrage…"
        case .running: return "Visible sur le réseau"
        case .failed(let m): return "Erreur : \(m)"
        }
    }
    var relayFormat: String { engine.relay.usesMP3 ? "MP3 (ffmpeg)" : "WAV (ffmpeg introuvable)" }

    init() {
        let d = UserDefaults.standard
        name = d.string(forKey: "name") ?? "SonosRelay"
        autoStart = d.object(forKey: "autoStart") as? Bool ?? true
        localPlayback = d.object(forKey: "localPlayback") as? Bool ?? true
        sonosEnabled = d.object(forKey: "sonosEnabled") as? Bool ?? false
        sonosIP = d.string(forKey: "sonosIP") ?? ""
        logExpanded = d.bool(forKey: "logExpanded")
        if let saved = d.string(forKey: "deviceID") {
            deviceID = saved
        } else {
            var b = (0..<6).map { _ in UInt8.random(in: 0...255) }
            b[0] = (b[0] | 0x02) & 0xFE
            deviceID = b.map { String(format: "%02X", $0) }.joined(separator: ":")
            d.set(deviceID, forKey: "deviceID")
        }
        engine.model = self
        engine.local.isEnabled = localPlayback
        engine.relay.isEnabled = sonosEnabled
        engine.relay.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
    }

    /// Démarrage automatique au lancement (appelé une fois par la vue).
    func launch() {
        guard !started else { return }
        started = true
        if autoStart { start() }
        if sonosEnabled { scan() }
    }

    func start() {
        guard !isActive else { return }
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        do { try engine.relay.startHTTP() } catch { append("Serveur de flux : \(error.localizedDescription)") }
        engine.server.start(name: clean, deviceID: deviceID, port: port)
        append("Déclaration de « \(clean) » (AirPlay, port \(port))")
    }

    func stop() {
        engine.server.stop()
        engine.relay.stopHTTP()
        engine.local.stop()
        streaming = false
        append("Service arrêté")
    }

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        Task {
            let found = await SonosClient.discover()
            speakers = found
            isScanning = false
            if sonosIP.isEmpty, found.count == 1 { sonosIP = found[0].ip }
            append("\(found.count) groupe(s) Sonos trouvé(s)")
        }
    }

    func append(_ text: String) {
        NSLog("[SonosRelay] %@", text)
        log.insert(LogEntry(text: text), at: 0)
        if log.count > 200 { log.removeLast() }
    }

    // MARK: Appelés depuis le moteur (sur le thread principal)

    fileprivate func sessionStarted(client: String) {
        streaming = true; clientName = client
        title = nil; artist = nil; album = nil; artwork = nil
        append("Lecture depuis \(client)")
        guard sonosEnabled, !sonosIP.isEmpty else { return }
        engine.relay.beginSession()
        let chosen = sonosIP
        guard let me = SonosClient.localIP(toward: chosen) else { sonosStatus = "Enceinte injoignable"; return }
        let scheme = engine.relay.usesMP3 ? "x-rincon-mp3radio" : "http"
        let uri = "\(scheme)://\(me):\(RelayStreamer.port)\(engine.relay.streamPath)"
        sonosStatus = "Envoi vers \(chosen)…"
        Task {
            // Seul le coordinateur du groupe accepte un flux pour tout le groupe.
            let ip = await SonosClient.coordinatorIP(for: chosen)
            playingIP = ip
            if ip != chosen { append("Sonos : coordinateur du groupe \(ip)") }
            try? await Task.sleep(for: .milliseconds(800))
            do {
                try await SonosClient.play(uri: uri, on: ip)
                sonosStatus = "Lecture sur Sonos"
                append("Sonos : \(uri)")
            } catch {
                sonosStatus = "Erreur Sonos"
                append("Sonos : \(error.localizedDescription)")
            }
        }
    }

    fileprivate func sessionEnded() {
        streaming = false
        append("Lecture terminée")
        let ip = playingIP ?? sonosIP
        playingIP = nil
        engine.relay.endSession()
        engine.local.flush()
        if sonosEnabled, !ip.isEmpty {
            sonosStatus = ""
            Task { await SonosClient.stopIfPlaying(marker: RelayStreamer.port.description, on: ip) }
        }
    }

    private func save(_ v: Any, _ key: String) { UserDefaults.standard.set(v, forKey: key) }
}

/// Pont thread-safe entre le récepteur (file réseau) et le modèle (thread principal).
nonisolated private final class Engine: RAOPServerDelegate {
    let server = RAOPServer()
    let local = LocalPlayer()
    let relay = RelayStreamer()
    weak var model: RelayModel?

    init() { server.delegate = self }

    private func main(_ f: @escaping @MainActor (RelayModel) -> Void) {
        Task { @MainActor [weak self] in if let m = self?.model { f(m) } }
    }

    func raopServerStateChanged(_ state: RAOPServer.State) {
        main { m in
            switch state {
            case .stopped: m.state = .stopped
            case .starting: m.state = .starting
            case .running: m.state = .running
            case .failed(let e): m.state = .failed(e); m.append("Erreur : \(e)")
            }
        }
    }
    func raopSessionStarted(client: String) { main { $0.sessionStarted(client: client) } }
    func raopSessionEnded() { main { $0.sessionEnded() } }
    func raopPCM(_ pcm: Data) { local.enqueue(pcm); relay.write(pcm) }
    func raopFlush() { local.flush() }
    func raopVolume(db: Float) { local.setVolume(db: db) }
    func raopMetadata(title: String?, artist: String?, album: String?) {
        main { $0.title = title; $0.artist = artist; $0.album = album }
    }
    func raopArtwork(_ data: Data) { main { $0.artwork = data } }
    func raopLog(_ text: String) { main { $0.append(text) } }
}
