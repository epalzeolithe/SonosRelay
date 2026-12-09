import CryptoKit
import Foundation
import Observation

/// Un relais AirPlay → un groupe Sonos : récepteur AirPlay 1 ou 2 annoncé sous le nom du groupe,
/// serveur de flux HTTP dédié, session de lecture, volume, pause/reprise.
@Observable
final class GroupRelay: Identifiable {
    enum State: Equatable { case stopped, starting, running, failed(String) }

    /// R1 : AirPlay 1 → flux MP3 ; R3 : AirPlay 2 → AirPlay 2 (latence réduite). Le mode R2 (AirPlay 2 → flux MP3) est désactivé.
    enum Mode: Int, CaseIterable { case r1 = 1, r3 = 3 }

    /// UUID du coordinateur Sonos.
    let id: String
    private(set) var name: String
    private(set) var ip: String
    /// Numéro d'emplacement : décale les ports (RTSP 7100+n, flux 8090+n).
    let slot: Int
    let deviceID: String
    var port: UInt16 { UInt16(7100 + slot) }
    var streamPort: UInt16 { UInt16(8090 + slot) }

    /// Réglage propre au groupe.
    var mode: Mode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "group.\(id).mode"); applyLead(); restartIfNeeded() }
    }

    /// R3 : délai (s) entre l'envoi et la lecture par l'enceinte. Pris en compte à la prochaine session ; trop court, le son saute.
    var delay: Double {
        didSet { UserDefaults.standard.set(delay, forKey: "group.\(id).delay") }
    }

    var state: State = .stopped
    var streaming = false
    var clientName = ""
    var title: String?
    var artist: String?
    var album: String?
    var artwork: Data?
    var progressBase: Double?
    var progressDate = Date()
    var progressRunning = true
    /// L'émetteur joue (false après une pause : FLUSH en AirPlay 1, vitesse 0 en AirPlay 2).
    var isPlaying: Bool { progressRunning }
    var duration: Double?
    var sonosStatus = ""
    /// Code à saisir sur l'iPhone pendant un appairage AirPlay 2 par code.
    var pairingPIN: String?
    /// Volume du groupe Sonos (0–100), nil tant qu'il n'a pas été lu.
    private(set) var volume: Int?
    /// L'émetteur peut être piloté (lecture/pause, suivant, précédent).
    private(set) var canControl = false
    @ObservationIgnored private var remote: DACPRemote?
    private(set) var sessionCount = 0
    private(set) var sessionStart: Date?

    @ObservationIgnored fileprivate let engine = GroupEngine()
    @ObservationIgnored weak var model: RelayModel?
    private var playingIP: String?
    private var streamURI: String?
    private var sonosPaused = false
    private var sonosCommand: Task<Void, Never>?
    private var pendingVolume: Int?
    private var sendingVolume = false
    private var announced: (name: String, mode: Mode)?

    /// Nom annoncé sur le réseau : nom du groupe + suffixe du protocole.
    var receiverName: String { "\(name)_R\(mode == .r1 ? 1 : 2)" }
    var isActive: Bool { state == .running || state == .starting }
    var deliveredSeconds: Double { engine.relay.deliveredSeconds }
    var relayFormat: String {
        if mode == .r3 { return "ALAC (AirPlay 2)" }
        return engine.relay.usesMP3 ? "MP3 (ffmpeg)" : "WAV (ffmpeg introuvable)"
    }

    var statusText: String {
        if streaming { return "Reçoit de \(clientName)" }
        switch state {
        case .stopped: return "Arrêté"
        case .starting: return "Démarrage…"
        case .running: return "Visible sur le réseau"
        case .failed(let m): return "Erreur : \(m)"
        }
    }

    init(speaker: SonosSpeaker, slot: Int, model: RelayModel) {
        id = speaker.uuid; name = speaker.name; ip = speaker.ip
        self.slot = slot
        self.model = model
        let d = UserDefaults.standard
        let legacy: Mode = d.object(forKey: "group.\(speaker.uuid).airplay2") as? Bool == false ? .r1 : .r3
        mode = Mode(rawValue: d.integer(forKey: "group.\(speaker.uuid).mode")) ?? legacy
        delay = d.object(forKey: "group.\(speaker.uuid).delay") as? Double ?? 0.5
        // Identifiant réseau stable propre au groupe (adresse « MAC » locale dérivée de l'UUID).
        var b = Array(SHA256.hash(data: Data("SonosRelay.\(speaker.uuid)".utf8)).prefix(6))
        b[0] = (b[0] | 0x02) & 0xFE
        deviceID = b.map { String(format: "%02X", $0) }.joined(separator: ":")
        engine.relay = RelayStreamer(port: UInt16(8090 + slot))
        engine.group = self
        engine.relay.isEnabled = true
        applyLead()
        engine.relay.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
    }

    func append(_ text: String) { model?.append("[\(name)] \(text)") }

    /// Avance avec laquelle l'audio AirPlay 2 reçu est relayé : grande pour remplir le tampon MP3 de Sonos, minime en R3.
    private func applyLead() { engine.server2.setLead(mode == .r3 ? 0.3 : 3) }

    // MARK: Cycle de vie

    func start() {
        guard !isActive else { return }
        do { try engine.relay.startHTTP() } catch { append("Serveur de flux : \(error.localizedDescription)") }
        startReceiver()
        refreshVolume()
    }

    private func startReceiver() {
        let n = receiverName
        announced = (n, mode)
        if mode != .r1 {
            engine.server2.start(name: n, deviceID: deviceID, port: port)
        } else {
            engine.server.start(name: n, deviceID: deviceID, port: port)
        }
        append("Déclaration de « \(n) » (mode R\(mode.rawValue), port \(port))")
    }

    /// Relance le récepteur seul (le serveur de flux reste en place) si le nom ou le protocole a changé.
    private func restartIfNeeded() {
        guard isActive, let a = announced, a.name != receiverName || a.mode != mode else { return }
        if streaming { sessionEnded() }
        if a.mode != .r1 { engine.server2.stop() } else { engine.server.stop() }
        startReceiver()
    }

    /// Mise à jour après une redécouverte (renommage du groupe, nouvelle adresse du coordinateur).
    func update(from s: SonosSpeaker) {
        if ip != s.ip { ip = s.ip }
        if name != s.name { name = s.name; restartIfNeeded() }
        refreshVolume()
    }

    /// Relit le volume du groupe (il peut changer depuis l'app Sonos), sauf pendant un envoi en cours.
    private func refreshVolume() {
        let target = playingIP ?? ip
        Task {
            guard let v = await SonosClient.groupVolume(on: target), !sendingVolume, pendingVolume == nil else { return }
            volume = v
        }
    }

    /// Volume réglé depuis l'app ou la page web.
    func setVolume(_ v: Int) {
        let v = max(0, min(100, v))
        guard v != volume else { return }
        volume = v
        pendingVolume = v
        flushVolume()
    }

    func stop() {
        announced = nil
        engine.takeSender()?.stop()
        engine.server.stop()
        engine.server2.stop()
        engine.relay.stopHTTP()
        streaming = false
        state = .stopped
    }

    /// Avant de quitter : arrête Sonos s'il joue encore notre flux, puis le récepteur.
    func stopForQuit() async {
        let direct = engine.sender != nil
        if !direct { await SonosClient.stopIfPlaying(marker: ":\(streamPort)/", on: playingIP ?? ip) }
        stop()
        if direct { try? await Task.sleep(for: .milliseconds(500)) } // le temps d'envoyer TEARDOWN
    }

    // MARK: Progression

    func elapsed(at now: Date) -> Double? {
        guard let base = progressBase else { return nil }
        let t = base + (progressRunning ? now.timeIntervalSince(progressDate) : 0)
        return max(0, duration.map { min(t, $0) } ?? t)
    }

    fileprivate func setProgress(elapsed: Double, duration: Double?) {
        progressBase = elapsed
        progressDate = Date()
        if let duration { self.duration = duration }
    }

    // MARK: Appelés depuis le moteur (thread principal)

    fileprivate func sessionStarted(client: String) {
        streaming = true; clientName = client
        sessionCount += 1; sessionStart = Date()
        title = nil; artist = nil; album = nil; artwork = nil
        progressBase = nil; duration = nil; progressRunning = true
        append("Lecture depuis \(client)")
        if mode == .r3 { startDirect(); return }
        engine.relay.beginSession()
        let chosen = ip
        guard let me = SonosClient.localIP(toward: chosen) else { sonosStatus = "Enceinte injoignable"; return }
        let scheme = engine.relay.usesMP3 ? "x-rincon-mp3radio" : "http"
        let uri = "\(scheme)://\(me):\(streamPort)\(engine.relay.streamPath)"
        sonosStatus = "Envoi vers \(chosen)…"
        streamURI = uri
        sonosPaused = false
        let start = Date()
        Task {
            // Seul le coordinateur du groupe accepte un flux pour tout le groupe.
            let target = await SonosClient.coordinatorIP(for: chosen)
            playingIP = target
            if target != chosen { append("Sonos : coordinateur du groupe \(target)") }
            do {
                try await SonosClient.play(uri: uri, on: target)
                sonosStatus = "Lecture sur Sonos"
                append(String(format: "Sonos : %@ (commande à +%.1f s)", uri, Date().timeIntervalSince(start)))
                flushVolume()
                Task { await measureLatency(ip: target, since: start) }
            } catch {
                sonosStatus = "Erreur Sonos"
                append("Sonos : \(error.localizedDescription)")
            }
        }
    }

    /// R3 : connexion AirPlay 2 au coordinateur du groupe, qui reçoit ensuite l'audio décodé.
    private func startDirect() {
        engine.takeSender()?.stop()
        let target = ip
        let sender = AirPlay2Sender(host: target, latency: delay)
        sender.log = { [weak self] t in Task { @MainActor in self?.append(t) } }
        engine.sender = sender
        sonosStatus = "Connexion AirPlay 2…"
        let start = Date()
        Task {
            do {
                try await sender.start(name: receiverName)
                guard engine.sender === sender else { return }
                playingIP = target
                sonosStatus = "Lecture sur Sonos (AirPlay 2)"
                append(String(format: "R3 : connecté à %@ en %.2f s, latence %.1f s", target, Date().timeIntervalSince(start), sender.latency))
                flushVolume()
            } catch {
                guard engine.sender === sender else { return }
                sonosStatus = "Erreur AirPlay 2"
                append("R3 : \(error.localizedDescription)")
            }
        }
    }

    /// Volume AirPlay (dB : -30…0, -144 = muet) → volume du groupe Sonos (0…100).
    fileprivate func airplayVolume(db: Float) {
        guard streaming else { return }
        pendingVolume = db <= -144 ? 0 : Int((max(0, min(1, (db + 30) / 30)) * 100).rounded())
        volume = pendingVolume
        flushVolume()
    }

    /// Envoie le dernier volume demandé au coordinateur (celui de la lecture en cours, sinon celui du groupe).
    private func flushVolume() {
        guard !sendingVolume else { return }
        sendingVolume = true
        Task {
            while let v = pendingVolume {
                let target = playingIP ?? ip
                pendingVolume = nil
                if let sender = engine.sender {
                    // R3 : volume transmis dans la session AirPlay (0 → muet, sinon -30…0 dB).
                    sender.setVolume(db: v == 0 ? -144 : -30 + 30 * Float(v) / 100)
                } else {
                    do { try await SonosClient.setGroupVolume(v, on: target) } catch { append("Volume Sonos : \(error.localizedDescription)") }
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            sendingVolume = false
        }
    }

    /// Diagnostic : la position Sonos (RelTime) avance depuis le premier son ; on en déduit la latence.
    private func measureLatency(ip: String, since start: Date) async {
        for delay in [8.0, 16.0] {
            try? await Task.sleep(for: .seconds(max(0, delay - Date().timeIntervalSince(start))))
            guard streaming, playingIP == ip, let st = await SonosClient.playbackState(on: ip) else { return }
            let now = Date().timeIntervalSince(start)
            let delivered = engine.relay.deliveredSeconds
            append(String(format: "Latence Sonos : %@, son sorti vers +%.1f s, réserve de l'enceinte %.1f s",
                          st.state, now - st.position, delivered - st.position))
        }
    }

    /// AirPlay 2 : à la pause ou au changement de piste, Sonos est arrêté aussitôt ; à la reprise, il est relancé sur le flux.
    fileprivate func playbackChanged(playing: Bool) {
        if let t = elapsed(at: Date()) { progressBase = t }
        progressDate = Date()
        progressRunning = playing
        if let sender = engine.sender {
            if !playing { sender.flush() }
            return
        }
        guard streaming, let target = playingIP, let uri = streamURI else { return }
        if !playing {
            guard !sonosPaused else { return }
            sonosPaused = true
            engine.relay.restartEncoder()
            engine.relay.dropClients()
            enqueueSonos {
                let start = Date()
                do {
                    try await SonosClient.soap("Stop", ip: target, args: [])
                    self.append(String(format: "Sonos : arrêt (%.1f s)", Date().timeIntervalSince(start)))
                } catch {
                    self.append(String(format: "Sonos : arrêt échoué après %.1f s : %@", Date().timeIntervalSince(start), error.localizedDescription))
                }
            }
        } else {
            guard sonosPaused else { return }
            sonosPaused = false
            enqueueSonos {
                let start = Date()
                do {
                    try await SonosClient.play(uri: uri, on: target)
                    self.append("Sonos : reprise")
                    self.flushVolume()
                    Task { await self.measureLatency(ip: target, since: start) }
                } catch { self.append("Sonos : \(error.localizedDescription)") }
            }
        }
    }

    private func enqueueSonos(_ work: @escaping @MainActor () async -> Void) {
        let previous = sonosCommand
        sonosCommand = Task {
            await previous?.value
            await work()
        }
    }

    fileprivate func setRemote(_ r: DACPRemote) {
        if remote == nil { append("Télécommande disponible") }
        remote = r; canControl = true
    }

    /// Commande envoyée à l'émetteur (iPhone, Mac).
    func control(_ command: DACPRemote.Command) {
        guard let remote else { return }
        remote.send(command) { [weak self] t in Task { @MainActor in self?.append(t) } }
    }

    fileprivate func sessionEnded() {
        streaming = false
        remote = nil; canControl = false
        append("Lecture terminée")
        let target = playingIP ?? ip
        playingIP = nil
        streamURI = nil
        sonosPaused = false
        pendingVolume = nil
        sonosStatus = ""
        if let sender = engine.takeSender() {
            append("R3 : fin, \(sender.sentPackets) paquets envoyés")
            sender.stop()
            return
        }
        engine.relay.endSession()
        let marker = ":\(streamPort)/"
        Task { await SonosClient.stopIfPlaying(marker: marker, on: target) }
    }

    fileprivate func receiverState(_ st: RAOPServer.State, airplay2: Bool) {
        guard (mode != .r1) == airplay2 else { return }
        switch st {
        case .stopped: state = .stopped
        case .starting: state = .starting
        case .running: state = .running
        case .failed(let e): state = .failed(e); append("Erreur : \(e)")
        }
    }
}

/// Pont thread-safe entre les récepteurs (files réseau) et le relais (thread principal).
nonisolated fileprivate final class GroupEngine: RAOPServerDelegate {
    let server = RAOPServer()
    let server2 = AirPlay2Server()
    var relay = RelayStreamer(port: 8090)
    weak var group: GroupRelay?
    private let lock = NSLock()
    private var _sender: AirPlay2Sender?
    /// Émetteur de la session R3 en cours (nil : l'audio part vers le flux HTTP).
    var sender: AirPlay2Sender? {
        get { lock.withLock { _sender } }
        set { lock.withLock { _sender = newValue } }
    }
    func takeSender() -> AirPlay2Sender? {
        lock.withLock { let s = _sender; _sender = nil; return s }
    }

    init() {
        server.delegate = self
        server2.delegate = self
        server2.onState = { [weak self] st in self?.stateChanged(st, airplay2: true) }
    }

    private func main(_ f: @escaping @MainActor (GroupRelay) -> Void) {
        Task { @MainActor [weak self] in if let g = self?.group { f(g) } }
    }

    func raopServerStateChanged(_ state: RAOPServer.State) { stateChanged(state, airplay2: false) }
    private func stateChanged(_ state: RAOPServer.State, airplay2: Bool) { main { $0.receiverState(state, airplay2: airplay2) } }
    func raopSessionStarted(client: String) { main { $0.sessionStarted(client: client) } }
    func raopSessionEnded() { main { $0.sessionEnded() } }
    func raopPCM(_ pcm: Data) { if let sender { sender.write(pcm) } else { relay.write(pcm) } }
    func raopFlush() {}
    func raopVolume(db: Float) { main { $0.airplayVolume(db: db) } }
    func raopMetadata(title: String?, artist: String?, album: String?) {
        main { $0.title = title; $0.artist = artist; $0.album = album }
    }
    func raopArtwork(_ data: Data) { main { $0.artwork = data } }
    func raopProgress(elapsed: Double, duration: Double?) { main { $0.setProgress(elapsed: elapsed, duration: duration) } }
    func raopPairingPIN(_ pin: String?) { main { $0.pairingPIN = pin } }
    func raopPlaybackChanged(playing: Bool) { main { $0.playbackChanged(playing: playing) } }
    func raopLog(_ text: String) { main { $0.append(text) } }
    func raopRemote(_ remote: DACPRemote) { main { $0.setRemote(remote) } }
}
