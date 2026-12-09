import CryptoKit
import Darwin
import dnssd
import Foundation
import Network

/// Récepteur AirPlay 2 : annonce `_airplay._tcp` + `_raop._tcp`, appairage HomeKit transitoire,
/// canal RTSP chiffré, audio « buffered » (TCP, AAC/ALAC chiffré ChaCha20) ou temps réel (UDP).
/// Pas d'horloge PTP : la lecture est cadencée sur l'horloge locale à partir de l'ancre envoyée par l'émetteur.
nonisolated final class AirPlay2Server {
    let queue = DispatchQueue(label: "airplay2.server")
    weak var delegate: RAOPServerDelegate?
    /// État du serveur (rapporté séparément pour ne pas se mélanger avec celui du récepteur AirPlay 1).
    var onState: ((RAOPServer.State) -> Void)?

    private var listener: NWListener?
    private var dnsRefs: [DNSServiceRef] = []
    private var sessions: [UUID: AirPlay2Session] = [:]
    private var activeSession: AirPlay2Session?

    private(set) var name = ""
    private(set) var deviceID = ""
    private(set) var identity: HAPIdentity!
    /// Identifiant public d'appairage (persistant).
    private(set) var pairingID = ""
    /// Code affiché pendant un appairage par code (après /pair-pin-start).
    private(set) var currentPIN: String?
    /// Avance du cadencement sur l'horloge (s) : plus grande pour le relais Sonos, dont elle remplit le tampon.
    private(set) var lead = 0.6
    func setLead(_ seconds: Double) { queue.async { self.lead = seconds } }

    /// Valeur de shairport-sync (0x1C340401C4A00 : audio, FairPlay « factice », ALAC/AAC/PCM, buffered, PTP,
    /// appairage HomeKit 46–48) + métadonnées classiques (15–17 : pochette, progression, texte DAAP).
    /// Le bit 14 est indispensable : sans /fp-setup, l'iPhone abandonne après pair-verify.
    static let features: UInt64 = 0x1C340_401F_CA00
    static var featuresText: String { String(format: "0x%X,0x%X", UInt32(features & 0xFFFF_FFFF), UInt32(features >> 32)) }
    /// `fex` : les 8 octets des features (petit-boutiste) en base64 sans remplissage.
    static var featuresEx: String {
        withUnsafeBytes(of: features.littleEndian) { Data($0) }.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    func start(name: String, deviceID: String, port: UInt16) {
        queue.async { [self] in
            stopLocked()
            onState?(.starting)
            self.name = name
            self.deviceID = deviceID
            let d = UserDefaults.standard
            // Identité propre à chaque récepteur : deux groupes ne doivent pas passer pour le même appareil.
            if let pi = d.string(forKey: "ap2PairingID.\(deviceID)") { pairingID = pi } else {
                pairingID = UUID().uuidString.lowercased()
                d.set(pairingID, forKey: "ap2PairingID.\(deviceID)")
            }
            // L'identifiant présenté à l'appairage doit être celui annoncé (`pi`).
            identity = HAPIdentity.load(id: pairingID, keyName: "ap2SigningKey.\(deviceID)")
            do {
                try listen(port: port, attempt: 0)
                let mac = deviceID.replacingOccurrences(of: ":", with: "")
                register(name: name, type: "_airplay._tcp", port: port, txt: airplayTXT)
                register(name: "\(mac)@\(name)", type: "_raop._tcp", port: port, txt: raopTXT)
            } catch {
                onState?(.failed(error.localizedDescription))
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopLocked()
            onState?(.stopped)
        }
    }

    /// Le port peut rester pris quelques instants par l'écoute précédente (redémarrage) : on réessaie.
    private func listen(port: UInt16, attempt: Int) throws {
        let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self, let l, self.listener === l else { return }
            switch st {
            case .ready: self.onState?(.running)
            case .failed(.posix(.EADDRINUSE)) where attempt < 10:
                l.cancel()
                self.queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                    guard let self, self.listener === l else { return }
                    try? self.listen(port: port, attempt: attempt + 1)
                }
            case .failed(let e): self.onState?(.failed(e.localizedDescription)); self.stop()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener = l
        l.start(queue: queue)
    }

    /// Code fixe à saisir sur l'iPhone (affiché aussi dans l'app).
    func startPINPairing() {
        let pin = "0000"
        currentPIN = pin
        delegate?.raopLog("Code d'appairage AirPlay : \(pin)")
        delegate?.raopPairingPIN(pin)
    }

    func pairingFinished() {
        guard currentPIN != nil else { return }
        currentPIN = nil
        delegate?.raopPairingPIN(nil)
    }

    private func stopLocked() {
        for r in dnsRefs { DNSServiceRefDeallocate(r) }
        dnsRefs.removeAll()
        listener?.cancel(); listener = nil
        for s in sessions.values { s.close() }
        sessions.removeAll()
        activeSession = nil
        pairingFinished()
    }

    // MARK: Bonjour

    var publicKeyHex: String { identity.publicKey.map { String(format: "%02x", $0) }.joined() }

    /// Mêmes champs, dans le même ordre, que shairport-sync.
    var airplayTXT: [(String, String)] {
        [
            ("acl", "0"), ("btaddr", "00:00:00:00:00:00"), ("deviceid", deviceID), ("fex", Self.featuresEx),
            ("features", Self.featuresText), ("flags", "0x4"), ("gid", pairingID), ("igl", "0"), ("gcgl", "0"),
            ("model", "SonosRelay"), ("protovers", "1.1"), ("pi", pairingID), ("psi", pairingID),
            ("pk", publicKeyHex), ("srcvers", "366.0"), ("vv", "0"),
        ]
    }

    var raopTXT: [(String, String)] {
        [
            ("cn", "0,1"), ("da", "true"), ("et", "0,4"), ("ft", Self.featuresText), ("md", "0,1,2"),
            ("am", "SonosRelay"), ("sf", "0x4"), ("tp", "UDP"), ("vn", "65537"), ("vs", "366.0"), ("vv", "2"),
            ("pk", publicKeyHex),
        ]
    }

    static func txtRecord(_ items: [(String, String)]) -> Data {
        var txt = Data()
        for (k, v) in items {
            let item = Data("\(k)=\(v)".utf8)
            txt.append(UInt8(item.count)); txt.append(item)
        }
        return txt
    }

    private func register(name: String, type: String, port: UInt16, txt items: [(String, String)]) {
        let txt = Self.txtRecord(items)
        var ref: DNSServiceRef?
        let err = txt.withUnsafeBytes { raw in
            DNSServiceRegister(&ref, 0, 0, name, type, nil, nil, port.bigEndian, UInt16(txt.count), raw.baseAddress, { _, _, err, name, type, _, ctx in
                let me = Unmanaged<AirPlay2Server>.fromOpaque(ctx!).takeUnretainedValue()
                let n = name.map { String(cString: $0) } ?? "?"
                me.delegate?.raopLog("Bonjour : \(err == kDNSServiceErr_NoError ? "enregistrement confirmé" : "erreur \(err)") (\(n))")
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        if err == kDNSServiceErr_NoError, let ref {
            DNSServiceSetDispatchQueue(ref, queue)
            dnsRefs.append(ref)
            delegate?.raopLog("Bonjour : annonce \(type) « \(name) »")
        } else {
            delegate?.raopLog("Bonjour : échec de l'annonce \(type) (\(err))")
        }
    }

    // MARK: Sessions

    private func accept(_ connection: NWConnection) {
        let s = AirPlay2Session(server: self, connection: connection)
        sessions[s.id] = s
        s.start()
    }

    func sessionWillStream(_ s: AirPlay2Session) {
        if let old = activeSession, old !== s { old.close(); delegate?.raopLog("Session précédente remplacée") }
        activeSession = s
    }

    func sessionClosed(_ s: AirPlay2Session) {
        sessions[s.id] = nil
        if activeSession === s { activeSession = nil }
    }
}

// MARK: - Session de contrôle

/// Une connexion de contrôle (RTSP/HTTP), chiffrée après l'appairage.
nonisolated final class AirPlay2Session {
    let id = UUID()
    private unowned let server: AirPlay2Server
    private let connection: NWConnection
    private let pairing: HAPPairing
    private var channel: HAPChannel?
    private var inbox = Data()
    private var closed = false
    private var clientName = "AirPlay"
    private var remoteKey: String?

    private var eventSocket: TCPServerSocket?
    private var timingSocket: UDPSocket?
    private var buffered: BufferedAudioStream?
    private var realtime: RealtimeAudioStream?
    private var streaming = false

    init(server: AirPlay2Server, connection: NWConnection) {
        self.server = server
        self.connection = connection
        pairing = HAPPairing(identity: server.identity)
        pairing.log = { [weak server] t in server?.delegate?.raopLog(t) }
        pairing.pin = { [weak server] in server?.currentPIN ?? "3939" }
        pairing.onPaired = { [weak server] in server?.pairingFinished() }
    }

    private var delegate: RAOPServerDelegate? { server.delegate }

    func start() {
        connection.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: server.queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        stopStreams()
        eventSocket?.close(); eventSocket = nil
        timingSocket?.close(); timingSocket = nil
        connection.cancel()
        server.sessionClosed(self)
    }

    private func stopStreams() {
        buffered?.close(); buffered = nil
        realtime?.close(); realtime = nil
        if streaming { streaming = false; delegate?.raopSessionEnded() }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.ingest(data) }
            if isComplete || error != nil {
                self.delegate?.raopLog("AirPlay 2 : connexion fermée par l'émetteur\(error.map { " (\($0))" } ?? "")\(self.channel == nil ? "" : " après chiffrement")")
                self.close()
            } else if !self.closed { self.receive() }
        }
    }

    private func ingest(_ data: Data) {
        if let channel {
            guard let plain = channel.decrypt(data) else {
                delegate?.raopLog("AirPlay 2 : trame chiffrée invalide")
                close(); return
            }
            inbox.append(plain)
        } else {
            inbox.append(data)
        }
        while let req = nextRequest() {
            handle(req)
            if closed { return }
        }
    }

    // MARK: Requêtes

    private struct Request {
        var method: String, path: String, version: String
        var headers: [String: String]
        var body: Data
    }

    private func nextRequest() -> Request? {
        guard let r = inbox.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: inbox[inbox.startIndex..<r.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ", maxSplits: 2).map(String.init)
        guard first.count >= 2 else { inbox.removeAll(); return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = r.upperBound
        guard inbox.distance(from: bodyStart, to: inbox.endIndex) >= length else { return nil }
        let body = Data(inbox[bodyStart..<inbox.index(bodyStart, offsetBy: length)])
        inbox.removeSubrange(inbox.startIndex..<inbox.index(bodyStart, offsetBy: length))
        // « rtsp://hôte/123 » → chemin seul.
        var path = first[1]
        if let u = URL(string: path), u.scheme != nil { path = u.path.isEmpty ? "/" : u.path }
        return Request(method: first[0], path: path, version: first.count > 2 ? first[2] : "RTSP/1.0", headers: headers, body: body)
    }

    private func respond(_ req: Request, status: String = "200 OK", headers: [(String, String)] = [], body: Data? = nil, contentType: String? = nil) {
        if !status.hasPrefix("200") { delegate?.raopLog("AirPlay 2 : \(req.method) \(req.path) → \(status)") }
        let proto = req.version.hasPrefix("HTTP") ? req.version : "RTSP/1.0"
        var s = "\(proto) \(status)\r\nCSeq: \(req.headers["cseq"] ?? "0")\r\nServer: AirTunes/366.0\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if let contentType { s += "Content-Type: \(contentType)\r\n" }
        s += "Content-Length: \(body?.count ?? 0)\r\n\r\n"
        var out = Data(s.utf8)
        if let body { out.append(body) }
        send(out)
    }

    private func respond(_ req: Request, plist: [String: Any]) {
        let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        respond(req, body: data ?? Data(), contentType: "application/x-apple-binary-plist")
    }

    private func send(_ data: Data) {
        let out = channel?.encrypt(data) ?? data
        connection.send(content: out, completion: .contentProcessed { _ in })
    }

    private func plist(_ data: Data) -> [String: Any] {
        guard !data.isEmpty else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }

    private static let quiet: Set<String> = ["/feedback", "/command"]

    /// Diagnostic : contenu complet des requêtes de session envoyées par l'émetteur (clés de chiffrement masquées),
    /// pour pouvoir imiter son séquencement dans l'émetteur R3.
    private func dumpForDiagnosis(_ req: Request) {
        guard ["SETUP", "SETPEERS", "SETPEERSX", "SETRATEANCHORTIME", "RECORD", "FLUSHBUFFERED"].contains(req.method) else { return }
        func clean(_ v: Any) -> Any {
            if let d = v as? [String: Any] {
                return d.reduce(into: [String: Any]()) { $0[$1.key] = ["shk", "ekey", "eiv"].contains($1.key) ? "<masqué>" : clean($1.value) }
            }
            if let a = v as? [Any] { return a.map(clean) }
            if let d = v as? Data { return "<\(d.count) octets>" }
            return v
        }
        let extra = req.headers.filter { !["user-agent", "cseq", "content-length", "content-type", "dacp-id", "active-remote", "client-instance"].contains($0.key) }
        var line = "AirPlay 2 [diag] \(req.method)"
        if !extra.isEmpty { line += " en-têtes \(extra)" }
        if !req.body.isEmpty, let o = try? PropertyListSerialization.propertyList(from: req.body, format: nil) {
            line += " corps \(clean(o))"
        }
        delegate?.raopLog(String(line.replacingOccurrences(of: "\n", with: " ").prefix(2500)))
    }

    private func handle(_ req: Request) {
        if !["SET_PARAMETER", "GET_PARAMETER"].contains(req.method), !Self.quiet.contains(req.path) {
            delegate?.raopLog("AirPlay 2 : \(req.method) \(req.path)")
        }
        if let ua = req.headers["user-agent"], clientName == "AirPlay" { clientName = ua }
        if let r = DACPRemote(headers: req.headers), r.key != remoteKey { remoteKey = r.key; delegate?.raopRemote(r) }
        dumpForDiagnosis(req)
        switch (req.method, req.path) {
        case ("GET", "/info"): info(req)
        case ("POST", "/pair-setup"):
            let out = pairing.pairSetup(req.body)
            respond(req, body: out, contentType: "application/octet-stream")
            if pairing.transient, let secret = pairing.sharedSecret, channel == nil { enableEncryption(secret) }
        case ("POST", "/pair-verify"):
            let out = pairing.pairVerify(req.body)
            respond(req, body: out, contentType: "application/octet-stream")
            if let secret = pairing.sharedSecret, channel == nil { enableEncryption(secret) }
        case ("POST", "/pair-pin-start"):
            server.startPINPairing()
            respond(req)
        case ("POST", "/command"): command(req)
        case ("POST", "/fp-setup"):
            if let out = FairPlaySetup.reply(to: req.body) {
                respond(req, body: out, contentType: "application/octet-stream")
            } else {
                respond(req, status: "400 Bad Request")
            }
        case ("POST", "/auth-setup"):
            respond(req, status: "501 Not Implemented") // MFi non pris en charge
        case ("POST", _): respond(req) // /feedback, /audioMode…
        case ("OPTIONS", _):
            respond(req, headers: [("Public", "ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, FLUSHBUFFERED, TEARDOWN, OPTIONS, POST, GET, PUT, GET_PARAMETER, SET_PARAMETER, SETPEERS, SETPEERSX, SETRATEANCHORTIME")])
        case ("SETUP", _): setup(req)
        case ("RECORD", _): respond(req, headers: [("Audio-Latency", "0")])
        case ("SETRATEANCHORTIME", _): anchor(req)
        case ("FLUSHBUFFERED", _): flushBuffered(req)
        case ("FLUSH", _): buffered?.flush(from: nil, until: nil); delegate?.raopFlush(); respond(req)
        case ("SET_PARAMETER", _): setParameter(req)
        case ("GET_PARAMETER", _):
            respond(req, body: Data("volume: 0.000000\r\n".utf8), contentType: "text/parameters")
        case ("SETPEERS", _), ("SETPEERSX", _): respond(req)
        case ("TEARDOWN", _): teardown(req)
        default:
            respond(req, status: "501 Not Implemented")
        }
    }

    /// Bascule le canal de contrôle en chiffré (après l'envoi de la réponse en clair).
    private func enableEncryption(_ secret: Data) {
        let ch = HAPChannel(secret: secret, salt: "Control-Salt",
                            incomingInfo: "Control-Write-Encryption-Key", outgoingInfo: "Control-Read-Encryption-Key")
        channel = ch
        delegate?.raopLog("AirPlay 2 : canal chiffré")
        // Octets déjà reçus après la requête d'appairage : ils sont chiffrés.
        if !inbox.isEmpty {
            let rest = inbox
            inbox.removeAll()
            if let plain = ch.decrypt(rest) { inbox.append(plain) }
        }
    }

    private func info(_ req: Request) {
        let txt = AirPlay2Server.txtRecord(server.airplayTXT)
        if let q = plist(req.body)["qualifier"] as? [String], q.contains("txtAirPlay") {
            respond(req, plist: ["txtAirPlay": txt]); return
        }
        var plist: [String: Any] = [
            "deviceID": server.deviceID, "name": server.name, "model": "SonosRelay",
            "features": NSNumber(value: AirPlay2Server.features), "featuresEx": AirPlay2Server.featuresEx, "statusFlags": 4,
            "pi": server.pairingID, "psi": server.pairingID, "pk": server.identity.publicKey,
            "sourceVersion": "366.0", "protocolVersion": "1.1", "vv": 0,
            "keepAliveSendStatsAsBody": false, "canRecordScreenStream": false, "screenDemoMode": false,
            "playbackCapabilities": ["supportsInterstitials": false, "supportsFPSSecureStop": false, "supportsUIForAudioOnlyContent": false],
            "initialVolume": -20.0, "txtAirPlay": txt,
        ]
        if case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint {
            plist["senderAddress"] = "\(host):\(port)"
        }
        respond(req, plist: plist)
    }

    // MARK: SETUP

    private func localIP() -> String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.localEndpoint else { return nil }
        switch host {
        case .ipv4(let a): return "\(a)".components(separatedBy: "%")[0]
        case .ipv6(let a):
            let raw = a.rawValue
            if raw.count == 16, raw[0..<10].allSatisfy({ $0 == 0 }), raw[10] == 0xff, raw[11] == 0xff {
                return raw.suffix(4).map(String.init).joined(separator: ".")
            }
            return "\(a)".components(separatedBy: "%")[0]
        default: return nil
        }
    }

    private func setup(_ req: Request) {
        let p = plist(req.body)
        guard let streams = p["streams"] as? [[String: Any]] else {
            // Premier SETUP : paramètres de session (horloge, canal d'événements).
            if let n = p["name"] as? String { clientName = n }
            let timing = p["timingProtocol"] as? String ?? "?"
            delegate?.raopLog("AirPlay 2 : session « \(clientName) » (horloge \(timing))")
            eventSocket?.close()
            eventSocket = TCPServerSocket(queue: server.queue)
            var resp: [String: Any] = ["eventPort": Int(eventSocket?.port ?? 0), "timingPort": 0]
            if timing == "NTP" {
                timingSocket?.close()
                timingSocket = UDPSocket(queue: server.queue)
                resp["timingPort"] = Int(timingSocket?.port ?? 0)
            } else if let ip = localIP() {
                resp["timingPeerInfo"] = ["Addresses": [ip], "ID": ip]
            }
            respond(req, plist: resp)
            return
        }

        var out: [[String: Any]] = []
        for s in streams {
            let type = (s["type"] as? NSNumber)?.intValue ?? 0
            let ct = (s["ct"] as? NSNumber)?.intValue ?? 0
            let spf = (s["spf"] as? NSNumber)?.uint32Value ?? 352
            let sr = (s["sr"] as? NSNumber)?.doubleValue ?? 44100
            let key = s["shk"] as? Data
            delegate?.raopLog("AirPlay 2 : flux type \(type), codec \(ct), \(Int(sr)) Hz, \(spf) éch./paquet")
            guard type == 103 || type == 96 else { out.append(["type": type]); continue }
            guard let key, key.count == 32 else { respond(req, status: "400 Bad Request"); return }
            guard let decoder = Self.decoder(ct: ct, spf: spf, sampleRate: sr) else {
                delegate?.raopLog("AirPlay 2 : codec \(ct) non pris en charge")
                respond(req, status: "415 Unsupported Media Type"); return
            }
            stopStreams()
            server.sessionWillStream(self)
            if type == 103 {
                guard let stream = BufferedAudioStream(queue: server.queue, key: key, decoder: decoder, sampleRate: sr, lead: server.lead) else {
                    respond(req, status: "500 Internal Server Error"); return
                }
                stream.delegate = delegate
                buffered = stream
                out.append(["type": 103, "dataPort": Int(stream.dataPort), "controlPort": Int(stream.controlPort),
                            "audioBufferSize": 8 * 1024 * 1024])
            } else {
                guard let stream = RealtimeAudioStream(queue: server.queue, key: key, decoder: decoder) else {
                    respond(req, status: "500 Internal Server Error"); return
                }
                stream.delegate = delegate
                realtime = stream
                out.append(["type": 96, "dataPort": Int(stream.dataPort), "controlPort": Int(stream.controlPort)])
            }
            streaming = true
            delegate?.raopSessionStarted(client: clientName)
        }
        respond(req, plist: ["streams": out])
    }

    static func decoder(ct: Int, spf: UInt32, sampleRate: Double) -> AudioPacketDecoder? {
        switch ct {
        case 1: return PCMBigEndianDecoder()
        case 2:
            var cfg = ALACConfig()
            cfg.frameLength = spf
            cfg.sampleRate = UInt32(sampleRate)
            return ALACDecoder(config: cfg)
        case 4: return AACDecoder(sampleRate: sampleRate, framesPerPacket: spf)
        default: return nil
        }
    }

    // MARK: Lecture

    private func anchor(_ req: Request) {
        let p = plist(req.body)
        let rate = (p["rate"] as? NSNumber)?.doubleValue ?? 0
        let rtp = (p["rtpTime"] as? NSNumber)?.uint32Value
        delegate?.raopLog("AirPlay 2 : ancre, vitesse \(rate)\(rtp.map { ", rtp \($0)" } ?? "")")
        if rate > 0 {
            buffered?.play(from: rtp)
        } else {
            buffered?.pause()
            delegate?.raopFlush()
        }
        delegate?.raopPlaybackChanged(playing: rate > 0)
        respond(req)
    }

    private func flushBuffered(_ req: Request) {
        let p = plist(req.body)
        let from = (p["flushFromSeq"] as? NSNumber)?.uint32Value
        let until = (p["flushUntilSeq"] as? NSNumber)?.uint32Value
        buffered?.flush(from: from, until: until)
        if from == nil { delegate?.raopFlush(); delegate?.raopPlaybackChanged(playing: false) }
        respond(req)
    }

    private func teardown(_ req: Request) {
        let p = plist(req.body)
        if p["streams"] != nil {
            stopStreams()
            respond(req)
        } else {
            respond(req, headers: [("Connection", "close")])
            // Fermer une fois la réponse partie.
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
        }
    }

    private func setParameter(_ req: Request) {
        let type = req.headers["content-type"] ?? ""
        if type.hasPrefix("text/parameters") {
            for line in String(decoding: req.body, as: UTF8.self).components(separatedBy: .newlines) {
                if line.hasPrefix("volume:"), let v = Float(line.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    delegate?.raopVolume(db: v)
                }
                if let p = RAOPSession.parseProgress(line) { delegate?.raopProgress(elapsed: p.elapsed, duration: p.duration) }
            }
        } else if type.contains("dmap") {
            let tags = RAOPSession.parseDMAP(req.body)
            delegate?.raopMetadata(title: tags["minm"], artist: tags["asar"], album: tags["asal"])
        } else if type.hasPrefix("image/"), !req.body.isEmpty {
            delegate?.raopArtwork(req.body)
        }
        respond(req)
    }

    /// Métadonnées MediaRemote (`updateMRNowPlayingInfo`), cherchées à n'importe quelle profondeur du plist.
    private func command(_ req: Request) {
        var found: [String: Any] = [:]
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                for (k, x) in d {
                    if k.hasPrefix("kMRMediaRemoteNowPlayingInfo") { found[k] = x } else { walk(x) }
                }
            } else if let a = v as? [Any] { a.forEach(walk) }
        }
        walk(plist(req.body))
        if let title = found["kMRMediaRemoteNowPlayingInfoTitle"] as? String {
            delegate?.raopMetadata(title: title, artist: found["kMRMediaRemoteNowPlayingInfoArtist"] as? String,
                                   album: found["kMRMediaRemoteNowPlayingInfoAlbum"] as? String)
        }
        if let el = (found["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? NSNumber)?.doubleValue {
            let dur = (found["kMRMediaRemoteNowPlayingInfoDuration"] as? NSNumber)?.doubleValue
            delegate?.raopProgress(elapsed: el, duration: dur.flatMap { $0 > 0 ? $0 : nil })
        }
        if let art = found["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data, !art.isEmpty { delegate?.raopArtwork(art) }
        respond(req)
    }
}

// MARK: - Flux audio

nonisolated enum AirPlay2Packet {
    /// Paquet RTP chiffré AirPlay 2 : en-tête 12 octets ‖ données ‖ étiquette 16 ‖ nonce 8.
    /// AAD = horodatage + SSRC (octets 4 à 11 de l'en-tête).
    static func decrypt(_ p: Data, key: SymmetricKey) -> Data? {
        guard p.count >= 12 + 16 + 8 else { return nil }
        let s = p.startIndex, e = p.endIndex
        let nonce = HAPCrypto.nonce(Data(p[(e - 8)..<e]))
        guard let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: p[(s + 12)..<(e - 24)], tag: p[(e - 24)..<(e - 8)]) else { return nil }
        return try? ChaChaPoly.open(box, using: key, authenticating: p[(s + 4)..<(s + 12)])
    }

    static func be32(_ p: Data, _ at: Int) -> UInt32 {
        let i = p.startIndex + at
        return UInt32(p[i]) << 24 | UInt32(p[i + 1]) << 16 | UInt32(p[i + 2]) << 8 | UInt32(p[i + 3])
    }
}

/// Audio « buffered » (type 103) : l'émetteur envoie en avance sur TCP ; on rejoue au rythme réel
/// à partir de l'ancre (SETRATEANCHORTIME), sur l'horloge locale.
nonisolated final class BufferedAudioStream {
    private struct Packet { var seq: UInt32; var ts: UInt32; var payload: Data }

    weak var delegate: RAOPServerDelegate?
    private let queue: DispatchQueue
    private let key: SymmetricKey
    private let decoder: AudioPacketDecoder
    private let sampleRate: Double
    private let data: TCPServerSocket
    private let control: UDPSocket
    private var incoming = Data()
    private var packets: [Packet] = []
    private var next = 0
    private var timer: DispatchSourceTimer?

    private var playing = false
    private var anchorTS: UInt32 = 0
    private var anchorTime: UInt64 = 0
    private var received = 0, failed = 0, played = 0
    /// Avance de l'envoi sur l'horloge : absorbe la gigue de la sortie et, pour Sonos, remplit son tampon d'avance.
    private let lead: Double

    var dataPort: UInt16 { data.port }
    var controlPort: UInt16 { control.port }

    init?(queue: DispatchQueue, key: Data, decoder: AudioPacketDecoder, sampleRate: Double, lead: Double) {
        guard let d = TCPServerSocket(queue: queue), let c = UDPSocket(queue: queue) else { return nil }
        self.queue = queue
        self.lead = lead
        self.key = SymmetricKey(data: key)
        self.decoder = decoder
        self.sampleRate = sampleRate
        data = d; control = c
        d.onConnect = { [weak self] in self?.incoming.removeAll() }
        d.onData = { [weak self] chunk in self?.ingest(chunk) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func close() {
        timer?.cancel(); timer = nil
        data.close(); control.close()
        delegate?.raopLog("AirPlay 2 : \(received) paquets reçus, \(played) joués\(failed > 0 ? ", \(failed) illisibles" : "")")
    }

    private func ingest(_ chunk: Data) {
        incoming.append(chunk)
        while incoming.count >= 2 {
            let s = incoming.startIndex
            let len = Int(incoming[s]) << 8 | Int(incoming[s + 1]) // longueur totale, préfixe inclus
            guard len >= 2 else { incoming.removeAll(); return }
            guard incoming.count >= len else { break }
            let p = Data(incoming[(s + 2)..<(s + len)])
            incoming.removeSubrange(s..<(s + len))
            guard p.count >= 36 else { continue }
            received += 1
            guard let payload = AirPlay2Packet.decrypt(p, key: key) else {
                failed += 1
                if failed == 1 { delegate?.raopLog("AirPlay 2 : paquet audio indéchiffrable") }
                continue
            }
            let seq = AirPlay2Packet.be32(p, 0) & Self.seqMask // numéro de séquence sur 23 bits (comme shairport-sync)
            packets.append(Packet(seq: seq, ts: AirPlay2Packet.be32(p, 4), payload: payload))
        }
    }

    /// Les numéros de séquence (paquets et FLUSHBUFFERED) tiennent sur 23 bits.
    static let seqMask: UInt32 = 0x7F_FFFF

    /// a < b dans l'espace circulaire des numéros 23 bits.
    private static func seqBefore(_ a: UInt32, _ b: UInt32) -> Bool {
        let d = (b &- a) & seqMask
        return d != 0 && d < 0x40_0000
    }

    private static func tsBefore(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }

    func play(from rtp: UInt32?) {
        guard !playing else { return } // ré-ancrage en cours de lecture : on garde notre propre cadence
        anchorTS = rtp ?? packets.dropFirst(next).first?.ts ?? 0
        anchorTime = DispatchTime.now().uptimeNanoseconds
        next = packets.firstIndex { !Self.tsBefore($0.ts, anchorTS) } ?? packets.count
        playing = true
    }

    func pause() { playing = false }

    func flush(from rawFrom: UInt32?, until rawUntil: UInt32?) {
        let from = rawFrom.map { $0 & Self.seqMask }, until = rawUntil.map { $0 & Self.seqMask }
        let before = packets.count
        defer { delegate?.raopLog("AirPlay 2 : vidage\(from == nil ? "" : " différé") jusqu'à \(until.map(String.init) ?? "la fin"), \(before - packets.count) paquets retirés, \(packets.count) restants") }
        if let until {
            packets.removeAll { p in Self.seqBefore(p.seq, until) && (from.map { !Self.seqBefore(p.seq, $0) } ?? true) }
        } else {
            packets.removeAll()
        }
        if from == nil { playing = false }
        // Vidage à l'arrêt (pause, changement de piste) : le décodeur AAC garde une trame d'avance,
        // qui ressortirait au début de la piste suivante.
        if !playing { decoder.reset() }
        next = min(next, packets.count)
        if !playing { next = 0 }
    }

    private func tick() {
        guard playing else { return }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - anchorTime) / 1e9
        let horizon = anchorTS &+ UInt32((elapsed + lead) * sampleRate)
        while next < packets.count, Self.tsBefore(packets[next].ts, horizon) {
            let p = packets[next]
            next += 1
            // Reste de l'ancienne piste arrivé avant l'ancre : à ne pas jouer.
            if Self.tsBefore(p.ts, anchorTS) { continue }
            if let pcm = decoder.decode(p.payload) { played += 1; delegate?.raopPCM(pcm) }
        }
        // On garde ~3 s déjà jouées (reprise après pause), on oublie le reste.
        let keepFrom = horizon &- UInt32(3 * sampleRate)
        var drop = 0
        while drop < next, Self.tsBefore(packets[drop].ts, keepFrom) { drop += 1 }
        if drop > 0 { packets.removeFirst(drop); next -= drop }
    }
}

/// Audio temps réel (type 96) : RTP/UDP chiffré, joué dans l'ordre d'arrivée.
nonisolated final class RealtimeAudioStream {
    weak var delegate: RAOPServerDelegate?
    private let key: SymmetricKey
    private let decoder: AudioPacketDecoder
    private let data: UDPSocket
    private let control: UDPSocket

    var dataPort: UInt16 { data.port }
    var controlPort: UInt16 { control.port }

    init?(queue: DispatchQueue, key: Data, decoder: AudioPacketDecoder) {
        guard let d = UDPSocket(queue: queue), let c = UDPSocket(queue: queue) else { return nil }
        self.key = SymmetricKey(data: key)
        self.decoder = decoder
        data = d; control = c
        d.onPacket = { [weak self] p, _ in self?.packet(p) }
    }

    private func packet(_ p: Data) {
        guard let payload = AirPlay2Packet.decrypt(p, key: key), let pcm = decoder.decode(payload) else { return }
        delegate?.raopPCM(pcm)
    }

    func close() { data.close(); control.close() }
}

// MARK: - Socket TCP d'écoute

/// Écoute TCP double pile sur un port libre choisi par le système (connu immédiatement, contrairement à NWListener).
nonisolated final class TCPServerSocket {
    private let fd: Int32
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var clients: [Int32: DispatchSourceRead] = [:]
    private(set) var port: UInt16 = 0
    var onData: ((Data) -> Void)?
    var onConnect: (() -> Void)?

    init?(queue: DispatchQueue) {
        self.queue = queue
        fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var off: Int32 = 0, on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_addr = in6addr_any
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard ok == 0, listen(fd, 4) == 0 else { Darwin.close(fd); return nil }
        var bound = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: bound.sin6_port)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptAll() }
        let descriptor = fd
        src.setCancelHandler { Darwin.close(descriptor) }
        source = src
        src.resume()
    }

    private func acceptAll() {
        while true {
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var big: Int32 = 1 << 20
            setsockopt(c, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(c, F_SETFL, O_NONBLOCK)
            let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: queue)
            src.setEventHandler { [weak self] in self?.read(c) }
            src.setCancelHandler { Darwin.close(c) }
            clients[c] = src
            src.resume()
            onConnect?()
        }
    }

    private func read(_ c: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(c, &buf, buf.count)
            if n > 0 { onData?(Data(buf[0..<n])); continue }
            if n == 0 || errno != EAGAIN { clients.removeValue(forKey: c)?.cancel() }
            return
        }
    }

    func close() {
        onData = nil; onConnect = nil
        for s in clients.values { s.cancel() }
        clients.removeAll()
        source?.cancel(); source = nil
    }
}
