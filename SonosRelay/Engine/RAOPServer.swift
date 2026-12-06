import CommonCrypto
import dnssd
import Foundation
import Network

/// Événements remontés par le récepteur (toujours appelés sur la file du serveur).
nonisolated protocol RAOPServerDelegate: AnyObject {
    func raopServerStateChanged(_ state: RAOPServer.State)
    func raopSessionStarted(client: String)
    func raopSessionEnded()
    func raopPCM(_ pcm: Data)
    func raopFlush()
    func raopVolume(db: Float)
    func raopMetadata(title: String?, artist: String?, album: String?)
    func raopArtwork(_ data: Data)
    /// Position de lecture (s) et durée de la piste (s), quand l'émetteur les fournit.
    func raopProgress(elapsed: Double, duration: Double?)
    func raopLog(_ text: String)
    /// Code d'appairage à afficher (AirPlay 2), nil pour le masquer.
    func raopPairingPIN(_ pin: String?)
    /// Lecture reprise / mise en pause par l'émetteur (AirPlay 2 : SETRATEANCHORTIME, FLUSHBUFFERED).
    func raopPlaybackChanged(playing: Bool)
    /// L'émetteur accepte d'être piloté (en-têtes DACP-ID et Active-Remote).
    func raopRemote(_ remote: DACPRemote)
}

extension RAOPServerDelegate {
    func raopRemote(_ remote: DACPRemote) {}
    func raopProgress(elapsed: Double, duration: Double?) {}
    func raopPairingPIN(_ pin: String?) {}
    func raopPlaybackChanged(playing: Bool) {}
}

/// Récepteur AirPlay 1 (RAOP) : annonce Bonjour `_raop._tcp`, RTSP, audio RTP/UDP chiffré AES, ALAC.
nonisolated final class RAOPServer {
    enum State: Equatable { case stopped, starting, running, failed(String) }

    let queue = DispatchQueue(label: "raop.server")
    weak var delegate: RAOPServerDelegate?
    private var listener: NWListener?
    private var sessions: [UUID: RAOPSession] = [:]
    private(set) var activeSession: RAOPSession?

    func start(name: String, deviceID: String, port: UInt16) {
        queue.async { [self] in
            stopLocked()
            delegate?.raopServerStateChanged(.starting)
            do {
                let mac = deviceID.replacingOccurrences(of: ":", with: "")
                register(name: "\(mac)@\(name)", port: port)
                try listen(port: port, deviceID: deviceID, name: name, attempt: 0)
            } catch {
                delegate?.raopServerStateChanged(.failed(error.localizedDescription))
            }
        }
    }

    /// Le port peut rester pris quelques instants par l'écoute précédente (redémarrage) : on réessaie.
    private func listen(port: UInt16, deviceID: String, name: String, attempt: Int) throws {
        let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        l.stateUpdateHandler = { [weak self, weak l] st in
            guard let self, let l, self.listener === l else { return }
            self.delegate?.raopLog("Listener : \(st)")
            switch st {
            case .ready: self.delegate?.raopServerStateChanged(.running)
            case .failed(.posix(.EADDRINUSE)) where attempt < 10:
                l.cancel()
                self.queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                    guard let self, self.listener === l else { return }
                    try? self.listen(port: port, deviceID: deviceID, name: name, attempt: attempt + 1)
                }
            case .failed(let e): self.delegate?.raopServerStateChanged(.failed(e.localizedDescription)); self.stop()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c, deviceID: deviceID, name: name) }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        queue.async { [self] in
            stopLocked()
            delegate?.raopServerStateChanged(.stopped)
        }
    }

    private var dnsRef: DNSServiceRef?

    private func register(name: String, port: UInt16) {
        var txt = Data()
        for (k, v) in Self.txt.sorted(by: { $0.key < $1.key }) {
            let item = Data("\(k)=\(v)".utf8)
            txt.append(UInt8(item.count)); txt.append(item)
        }
        var ref: DNSServiceRef?
        let err = txt.withUnsafeBytes { raw in
            DNSServiceRegister(&ref, 0, 0, name, "_raop._tcp", nil, nil, port.bigEndian, UInt16(txt.count), raw.baseAddress, { _, _, err, name, _, _, ctx in
                let me = Unmanaged<RAOPServer>.fromOpaque(ctx!).takeUnretainedValue()
                me.delegate?.raopLog("Bonjour : enregistrement \(err == kDNSServiceErr_NoError ? "confirmé" : "erreur \(err)") (\(name.map { String(cString: $0) } ?? "?"))")
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        if err == kDNSServiceErr_NoError, let ref {
            DNSServiceSetDispatchQueue(ref, queue)
            dnsRef = ref
            delegate?.raopLog("Bonjour : annonce _raop._tcp « \(name) »")
        } else {
            delegate?.raopLog("Bonjour : échec de l'annonce (\(err))")
        }
    }

    private func stopLocked() {
        if let dnsRef { DNSServiceRefDeallocate(dnsRef); self.dnsRef = nil }
        listener?.cancel(); listener = nil
        for s in sessions.values { s.close() }
        sessions.removeAll()
    }

    static let txt: [String: String] = [
        "txtvers": "1", "ch": "2", "cn": "0,1", "da": "true", "et": "0,1", "md": "0,1,2", "pw": "false",
        "sr": "44100", "ss": "16", "tp": "UDP", "vn": "65537", "vs": "130.14", "sf": "0x4",
        // Profil d'un récepteur AirPlay 1 générique (comme shairport-sync) : un modèle Apple réel
        // (ex. AirPort10,115, compatible AirPlay 2) pousse iOS à tenter un appairage AirPlay 2 puis à refuser.
        "am": "SonosRelay,1", "ek": "1", "sv": "false", "sm": "false",
    ]

    private func accept(_ connection: NWConnection, deviceID: String, name: String) {
        let session = RAOPSession(server: self, connection: connection, deviceID: deviceID)
        sessions[session.id] = session
        session.start()
    }

    // Appelés par les sessions (sur `queue`).

    func sessionWillStream(_ s: RAOPSession) {
        if let old = activeSession, old !== s { old.close(); delegate?.raopLog("Session précédente remplacée") }
        activeSession = s
    }

    func sessionClosed(_ s: RAOPSession) {
        sessions[s.id] = nil
        if activeSession === s { activeSession = nil }
    }
}

/// Une connexion RTSP = une session AirPlay.
nonisolated final class RAOPSession {
    let id = UUID()
    private unowned let server: RAOPServer
    private let connection: NWConnection
    private let deviceID: String
    private var inbox = Data()
    private var closed = false

    // Flux
    private var aesKey: Data?
    private var aesIV: Data?
    private var decoder: ALACDecoder?
    private var pcmBigEndian = false
    private var audioSocket: UDPSocket?
    private var controlSocket: UDPSocket?
    private var timingSocket: UDPSocket?
    private var clientControlPort: UInt16 = 0
    private var clientAddr: sockaddr_storage?
    private var clientName = "AirPlay"
    private var remoteKey: String?
    private var streaming = false
    private var announced = false

    // Réordonnancement
    private var nextSeq: UInt16?
    /// Pause (FLUSH) en cours : la lecture reprend au premier paquet à partir de `resumeTS`.
    private var paused = false
    private var resumeTS: UInt32?
    private var pending: [UInt16: Data] = [:]
    private var gapSince: Date?
    private var timer: DispatchSourceTimer?
    private var packetCount = 0
    private var decodedCount = 0

    init(server: RAOPServer, connection: NWConnection, deviceID: String) {
        self.server = server
        self.connection = connection
        self.deviceID = deviceID
    }

    private var delegate: RAOPServerDelegate? { server.delegate }

    func start() {
        connection.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.close() }
            if case .cancelled = st { self?.close() }
        }
        connection.start(queue: server.queue)
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        timer?.cancel(); timer = nil
        audioSocket?.close(); controlSocket?.close(); timingSocket?.close()
        connection.cancel()
        if streaming { streaming = false; delegate?.raopLog("Paquets : \(packetCount) reçus, \(decodedCount) décodés"); delegate?.raopSessionEnded() }
        server.sessionClosed(self)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.inbox.append(data); self.processInbox() }
            if isComplete || error != nil { self.close() } else { self.receive() }
        }
    }

    // MARK: RTSP

    private struct Request {
        var method: String, uri: String
        var headers: [String: String]
        var body: Data
    }

    private func processInbox() {
        while let req = nextRequest() { handle(req) }
    }

    private func nextRequest() -> Request? {
        let sep = Data("\r\n\r\n".utf8)
        guard let r = inbox.range(of: sep) else { return nil }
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
        return Request(method: first[0], uri: first[1], headers: headers, body: body)
    }

    private func respond(_ req: Request, status: String = "200 OK", headers: [(String, String)] = [], body: Data? = nil) {
        if !status.hasPrefix("200") { delegate?.raopLog("RTSP \(req.method) \(req.uri) → \(status)") }
        var s = "RTSP/1.0 \(status)\r\nCSeq: \(req.headers["cseq"] ?? "0")\r\nServer: AirTunes/220.68\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if let body { s += "Content-Length: \(body.count)\r\n" }
        s += "\r\n"
        var out = Data(s.utf8)
        if let body { out.append(body) }
        connection.send(content: out, completion: .contentProcessed { _ in })
    }

    private func handle(_ req: Request) {
        // Journal des requêtes (sauf celles qui reviennent en boucle pendant la lecture).
        if !["SET_PARAMETER", "GET_PARAMETER", "FLUSH"].contains(req.method) {
            delegate?.raopLog("RTSP \(req.method) \(req.uri)\(req.headers["apple-challenge"] != nil ? " (défi)" : "")")
        }
        if let ua = req.headers["user-agent"], req.method == "ANNOUNCE" || req.method == "OPTIONS" { clientName = ua }
        if let r = DACPRemote(headers: req.headers), r.key != remoteKey { remoteKey = r.key; delegate?.raopRemote(r) }
        switch req.method {
        case "OPTIONS": options(req)
        case "ANNOUNCE": announce(req)
        case "SETUP": setup(req)
        case "RECORD": record(req)
        case "FLUSH":
            resetBuffer(); delegate?.raopFlush()
            pauseFromSender(req)
            respond(req, headers: [("RTP-Info", "rtptime=0")])
        case "SET_PARAMETER": setParameter(req)
        case "GET_PARAMETER": respond(req, headers: [("Content-Type", "text/parameters")], body: Data("volume: 0.000000\r\n".utf8))
        case "TEARDOWN":
            respond(req, headers: [("Connection", "close")])
            close()
        case "PAUSE": resetBuffer(); delegate?.raopFlush(); pauseFromSender(req); respond(req)
        default:
            delegate?.raopLog("RTSP non géré : \(req.method)")
            respond(req, status: "501 Not Implemented")
        }
    }

    private func options(_ req: Request) {
        var hdrs: [(String, String)] = [("Public", "ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER")]
        if let challenge = req.headers["apple-challenge"] {
            if let resp = appleResponse(challenge) { hdrs.append(("Apple-Response", resp)) }
            else { delegate?.raopLog("Défi Apple-Challenge illisible : \(challenge)") }
        }
        respond(req, headers: hdrs)
    }

    private func localAddressBytes() -> Data {
        if case let .hostPort(host, _)? = connection.currentPath?.localEndpoint {
            switch host {
            case .ipv4(let a): return a.rawValue
            case .ipv6(let a):
                let raw = a.rawValue
                // ::ffff:a.b.c.d → IPv4
                if raw.count == 16, raw[0..<10].allSatisfy({ $0 == 0 }), raw[10] == 0xff, raw[11] == 0xff { return raw.suffix(4) }
                return raw
            default: break
            }
        }
        return Data(count: 4)
    }

    private func appleResponse(_ challenge: String) -> String? {
        var b64 = challenge.replacingOccurrences(of: " ", with: "+")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let c = Data(base64Encoded: b64) else { return nil }
        var msg = c
        msg.append(localAddressBytes())
        msg.append(contentsOf: deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) })
        while msg.count < 32 { msg.append(0) }
        guard let sig = RAOPKey.sign(msg) else { return nil }
        return sig.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    private func announce(_ req: Request) {
        let sdp = String(decoding: req.body, as: UTF8.self)
        var fmtp: String?, rsa: String?, iv: String?, rtpmap = ""
        for raw in sdp.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("a=") else { continue }
            let kv = line.dropFirst(2)
            if kv.hasPrefix("fmtp:") { fmtp = String(kv.dropFirst(5)) }
            else if kv.hasPrefix("rsaaeskey:") { rsa = String(kv.dropFirst(10)) }
            else if kv.hasPrefix("aesiv:") { iv = String(kv.dropFirst(6)) }
            else if kv.hasPrefix("rtpmap:") { rtpmap = String(kv.dropFirst(7)) }
        }
        func b64(_ s: String) -> Data? {
            var t = s.trimmingCharacters(in: .whitespaces)
            while t.count % 4 != 0 { t += "=" }
            return Data(base64Encoded: t)
        }
        if let rsa, let iv, let enc = b64(rsa), let ivData = b64(iv) {
            guard let key = RAOPKey.decryptOAEP(enc), key.count == 16 else {
                delegate?.raopLog("Clé AES illisible")
                respond(req, status: "400 Bad Request"); return
            }
            aesKey = key; aesIV = ivData
        } else { aesKey = nil; aesIV = nil }

        if rtpmap.contains("L16") {
            pcmBigEndian = true; decoder = nil
        } else if let fmtp, let cfg = ALACConfig(fmtp: fmtp), let d = ALACDecoder(config: cfg) {
            decoder = d; pcmBigEndian = false
        } else {
            delegate?.raopLog("Codec non pris en charge : \(rtpmap)")
            respond(req, status: "415 Unsupported Media Type"); return
        }
        announced = true
        server.sessionWillStream(self)
        respond(req)
    }

    private func setup(_ req: Request) {
        guard announced else { respond(req, status: "455 Method Not Valid in This State"); return }
        let transport = req.headers["transport"] ?? ""
        for part in transport.split(separator: ";") {
            let kv = part.split(separator: "=")
            if kv.count == 2, kv[0] == "control_port" { clientControlPort = UInt16(kv[1]) ?? 0 }
        }
        audioSocket?.close(); controlSocket?.close(); timingSocket?.close()
        guard let a = UDPSocket(queue: server.queue), let c = UDPSocket(queue: server.queue), let t = UDPSocket(queue: server.queue) else {
            respond(req, status: "500 Internal Server Error"); return
        }
        a.onPacket = { [weak self] data, from in self?.audioPacket(data, from: from) }
        c.onPacket = { [weak self] data, from in self?.controlPacket(data, from: from) }
        audioSocket = a; controlSocket = c; timingSocket = t
        respond(req, headers: [
            ("Transport", "RTP/AVP/UDP;unicast;mode=record;server_port=\(a.port);control_port=\(c.port);timing_port=\(t.port)"),
            ("Session", "1"), ("Audio-Jack-Status", "connected; type=analog"),
        ])
    }

    private func record(_ req: Request) {
        guard audioSocket != nil else { respond(req, status: "455 Method Not Valid in This State"); return }
        streaming = true
        resetBuffer()
        let t = DispatchSource.makeTimerSource(queue: server.queue)
        t.schedule(deadline: .now() + .milliseconds(30), repeating: .milliseconds(30))
        t.setEventHandler { [weak self] in self?.checkGap() }
        t.resume(); timer = t
        respond(req, headers: [("Audio-Latency", "11025"), ("Session", "1")])
        delegate?.raopSessionStarted(client: clientName)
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
        } else if type.hasPrefix("image/") {
            delegate?.raopArtwork(req.body)
        }
        respond(req)
    }

    /// `progress: début/courant/fin` (horodatages RTP à 44,1 kHz) → position et durée en secondes.
    static func parseProgress(_ line: String) -> (elapsed: Double, duration: Double?)? {
        guard line.hasPrefix("progress:") else { return nil }
        let v = line.dropFirst(9).split(separator: "/").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard v.count == 3, v[1] >= v[0] else { return nil }
        let end = v[2] - v[0]
        return ((v[1] - v[0]) / 44100, end > 0 && end < 1e11 ? end / 44100 : nil)
    }

    static func parseDMAP(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        let b = [UInt8](data)
        var i = 0
        while i + 8 <= b.count {
            let tag = String(decoding: b[i..<i + 4], as: UTF8.self)
            let len = Int(b[i + 4]) << 24 | Int(b[i + 5]) << 16 | Int(b[i + 6]) << 8 | Int(b[i + 7])
            let end = min(i + 8 + len, b.count)
            let value = Data(b[(i + 8)..<end])
            if tag == "mlit" { out.merge(parseDMAP(value)) { a, _ in a } }
            else if ["minm", "asar", "asal"].contains(tag) { out[tag] = String(decoding: value, as: UTF8.self) }
            i = end
        }
        return out
    }

    // MARK: Audio

    /// Pause ou changement de piste (FLUSH) : Sonos est arrêté aussitôt, sinon il joue encore sa réserve.
    /// Les paquets antérieurs au point indiqué (RTP-Info: rtptime=…) arrivés en retard ne relancent pas la lecture.
    private func pauseFromSender(_ req: Request) {
        guard streaming else { return }
        resumeTS = (req.headers["rtp-info"] ?? "").split(separator: ";")
            .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("rtptime=") }
            .flatMap { UInt32($0.split(separator: "=").last ?? "") }
        if !paused { paused = true; delegate?.raopPlaybackChanged(playing: false) }
    }

    private func resetBuffer() {
        nextSeq = nil; pending.removeAll(); gapSince = nil
    }

    private func audioPacket(_ data: Data, from: sockaddr_storage) {
        guard streaming, data.count > 12 else { return }
        clientAddr = from
        if paused {
            let p = data.startIndex
            let ts = UInt32(data[p + 4]) << 24 | UInt32(data[p + 5]) << 16 | UInt32(data[p + 6]) << 8 | UInt32(data[p + 7])
            if let r = resumeTS, Int32(bitPattern: ts &- r) < 0 { return } // reste d'avant la pause
            paused = false; resumeTS = nil
            delegate?.raopPlaybackChanged(playing: true)
        }
        insertRTP(data)
    }

    private func controlPacket(_ data: Data, from: sockaddr_storage) {
        guard streaming, data.count > 4 else { return }
        clientAddr = from
        let type = data[data.startIndex + 1] & 0x7F
        if type == 0x56, data.count > 16 { insertRTP(data.dropFirst(4)) } // paquet retransmis
        // 0x54 : synchronisation — inutile ici, on lit dans l'ordre d'arrivée.
    }

    private func insertRTP(_ packet: Data) {
        let p = packet.startIndex
        let seq = UInt16(packet[p + 2]) << 8 | UInt16(packet[p + 3])
        let payload = Data(packet.dropFirst(12))
        if nextSeq == nil { nextSeq = seq }
        guard Int16(bitPattern: seq &- nextSeq!) >= 0 else { return }
        pending[seq] = payload
        if pending.count > 512 { // décrochage : on se recale
            nextSeq = pending.keys.min { Int16(bitPattern: $0 &- nextSeq!) < Int16(bitPattern: $1 &- nextSeq!) }
        }
        drain()
    }

    private func drain() {
        while let n = nextSeq, let payload = pending.removeValue(forKey: n) {
            output(payload)
            nextSeq = n &+ 1
            gapSince = nil
        }
        if !pending.isEmpty, gapSince == nil, let n = nextSeq {
            gapSince = Date()
            var count: UInt16 = 1
            while pending[n &+ count] == nil, count < 64 { count += 1 }
            requestRetransmit(first: n, count: count)
        }
    }

    private func checkGap() {
        guard let since = gapSince, Date().timeIntervalSince(since) > 0.15, let n = nextSeq else { return }
        nextSeq = n &+ 1 // trop tard : on abandonne ce paquet
        gapSince = nil
        drain()
    }

    private func requestRetransmit(first: UInt16, count: UInt16) {
        guard let addr = clientAddr, clientControlPort != 0 else { return }
        let pkt = Data([0x80, 0xD5, 0x00, 0x01, UInt8(first >> 8), UInt8(first & 255), UInt8(count >> 8), UInt8(count & 255)])
        controlSocket?.send(pkt, to: addr, port: clientControlPort)
    }

    private func output(_ payload: Data) {
        var data = payload
        if let key = aesKey, let iv = aesIV, data.count >= 16 {
            let n = data.count & ~15
            var out = [UInt8](repeating: 0, count: n)
            var moved = 0
            let status = data.withUnsafeBytes { src in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, k.baseAddress, 16, v.baseAddress,
                                src.baseAddress, n, &out, n, &moved)
                    }
                }
            }
            guard status == kCCSuccess else { return }
            data.replaceSubrange(data.startIndex..<data.startIndex + n, with: out)
        }
        packetCount += 1
        if pcmBigEndian {
            var swapped = data
            swapped.withUnsafeMutableBytes { raw in
                let u = raw.bindMemory(to: UInt16.self)
                for i in 0..<u.count { u[i] = UInt16(bigEndian: u[i]) }
            }
            delegate?.raopPCM(swapped)
        } else if let pcm = decoder?.decode(data) {
            decodedCount += 1
            delegate?.raopPCM(pcm)
        } else if packetCount - decodedCount == 1 {
            delegate?.raopLog("Échec de décodage ALAC (paquet de \(data.count) octets)")
        }
    }
}

// MARK: - Télécommande DACP

/// Pilotage de l'émetteur (lecture/pause, suivant, précédent) : il annonce `_dacp._tcp` sous le nom
/// « iTunes_Ctrl_<DACP-ID> » et n'accepte que les requêtes portant son en-tête Active-Remote.
nonisolated final class DACPRemote: Sendable {
    enum Command: String, Sendable { case playPause = "playpause", next = "nextitem", previous = "previtem" }

    let dacpID: String
    let activeRemote: String
    var key: String { dacpID + "/" + activeRemote }
    private static let queue = DispatchQueue(label: "dacp.remote")

    init?(headers: [String: String]) {
        guard let id = headers["dacp-id"], let ar = headers["active-remote"], !id.isEmpty, !ar.isEmpty else { return nil }
        dacpID = id; activeRemote = ar
    }

    func send(_ command: Command, log: @escaping @Sendable (String) -> Void) {
        let endpoint = NWEndpoint.service(name: "iTunes_Ctrl_\(dacpID)", type: "_dacp._tcp", domain: "local.", interface: nil)
        let c = NWConnection(to: endpoint, using: .tcp)
        let req = "GET /ctrl-int/1/\(command.rawValue) HTTP/1.1\r\nHost: iTunes_Ctrl_\(dacpID)\r\nActive-Remote: \(activeRemote)\r\nConnection: close\r\n\r\n"
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                c.send(content: Data(req.utf8), completion: .contentProcessed { _ in
                    c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                        let line = data.flatMap { String(decoding: $0, as: UTF8.self).components(separatedBy: "\r\n").first } ?? "pas de réponse"
                        log("Télécommande \(command.rawValue) : \(line)")
                        c.cancel()
                    }
                })
            case .failed(let e), .waiting(let e):
                log("Télécommande \(command.rawValue) : \(e.localizedDescription)")
                c.cancel()
            default: break
            }
        }
        c.start(queue: Self.queue)
        Self.queue.asyncAfter(deadline: .now() + 5) { c.cancel() }
    }
}
