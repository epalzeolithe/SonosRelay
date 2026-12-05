import Foundation
import Network
import Observation

/// Déclare sur le réseau (Bonjour) un récepteur AirPlay : `_airplay._tcp` et `_raop._tcp`.
/// Les connexions entrantes sont comptées et journalisées ; le protocole AirPlay lui-même
/// (appairage, flux audio) n'est pas encore implémenté.
@Observable
final class AirPlayAdvertiser {
    enum State: Equatable {
        case stopped, starting, running
        case failed(String)
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let date = Date()
        let text: String
    }

    var name: String { didSet { UserDefaults.standard.set(name, forKey: "name") } }
    var state: State = .stopped
    var connectionCount = 0
    var log: [LogEntry] = []

    let airplayPort: UInt16 = 7000
    let raopPort: UInt16 = 7001
    /// Identifiant (pseudo adresse MAC) stable, requis dans le nom du service RAOP.
    let deviceID: String

    private var listeners: [NWListener] = []

    init() {
        name = UserDefaults.standard.string(forKey: "name") ?? "SonosRelay"
        if let saved = UserDefaults.standard.string(forKey: "deviceID") {
            deviceID = saved
        } else {
            var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
            bytes[0] = (bytes[0] | 0x02) & 0xFE // adresse locale, unicast
            deviceID = bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
            UserDefaults.standard.set(deviceID, forKey: "deviceID")
        }
    }

    var isActive: Bool { state == .running || state == .starting }

    func start() {
        guard !isActive else { return }
        state = .starting
        do {
            let airplay = try makeListener(port: airplayPort, type: "_airplay._tcp",
                                           serviceName: name, txt: airplayTXT())
            let raop = try makeListener(port: raopPort, type: "_raop._tcp",
                                        serviceName: "\(deviceID.replacingOccurrences(of: ":", with: ""))@\(name)",
                                        txt: raopTXT())
            listeners = [airplay, raop]
            listeners.forEach { $0.start(queue: .main) }
            append("Déclaration de « \(name) » (AirPlay :\(airplayPort), RAOP :\(raopPort))")
        } catch {
            fail(error.localizedDescription)
        }
    }

    func stop() {
        listeners.forEach { $0.cancel() }
        listeners = []
        state = .stopped
        append("Service arrêté")
    }

    // MARK: - Privé

    private func makeListener(port: UInt16, type: String, serviceName: String,
                              txt: [String: String]) throws -> NWListener {
        let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        listener.service = NWListener.Service(name: serviceName, type: type,
                                              txtRecord: NWTXTRecord(txt))
        listener.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                if self.state != .running, self.listeners.allSatisfy({ $0.state == .ready }) {
                    self.state = .running
                }
            case .failed(let error):
                self.fail(error.localizedDescription)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connectionCount += 1
            self.append("Connexion de \(connection.endpoint) sur :\(port)")
            connection.start(queue: .main)
            // Protocole non implémenté : on répond proprement puis on ferme.
            let reply = Data("RTSP/1.0 501 Not Implemented\r\nContent-Length: 0\r\n\r\n".utf8)
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
        return listener
    }

    private func airplayTXT() -> [String: String] {
        ["deviceid": deviceID, "features": "0x5A7FFFF7,0x1E", "flags": "0x4",
         "model": "AppleTV3,2", "srcvers": "220.68", "pk": String(repeating: "0", count: 64),
         "vv": "2"]
    }

    private func raopTXT() -> [String: String] {
        ["txtvers": "1", "ch": "2", "cn": "0,1", "da": "true", "et": "0,1", "md": "0,1,2",
         "pw": "false", "sr": "44100", "ss": "16", "tp": "UDP", "vn": "65537",
         "vs": "220.68", "am": "AppleTV3,2", "sf": "0x4"]
    }

    private func fail(_ message: String) {
        listeners.forEach { $0.cancel() }
        listeners = []
        state = .failed(message)
        append("Erreur : \(message)")
    }

    private func append(_ text: String) {
        log.insert(LogEntry(text: text), at: 0)
        if log.count > 200 { log.removeLast() }
    }
}
