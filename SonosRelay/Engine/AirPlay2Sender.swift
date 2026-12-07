import CryptoKit
import Darwin
import Foundation

/// Émetteur AirPlay 2 « temps réel » (mode R3) : appairage transitoire, canal RTSP chiffré, flux type 96
/// (ALAC non compressé, chiffré ChaCha20-Poly1305), horloge NTP, paquets de synchronisation et retransmissions.
nonisolated final class AirPlay2Sender {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let sampleRate = 44100.0
    static let framesPerPacket = 352

    private let host: String
    private let port: UInt16
    /// Délai entre l'envoi d'un échantillon et sa restitution par l'enceinte.
    let latency: Double
    var log: ((String) -> Void)?

    /// Audio, synchronisation, réponses d'horloge.
    private let queue = DispatchQueue(label: "airplay2.sender", qos: .userInteractive)
    /// Requêtes RTSP (bloquantes) : séparées pour que l'horloge réponde pendant un SETUP.
    private let rtsp = DispatchQueue(label: "airplay2.sender.rtsp")

    // Côté `rtsp`
    private var fd: Int32 = -1
    private var eventFD: Int32 = -1
    private var eventSource: DispatchSourceRead?
    private var channel: HAPChannel?
    private var plain = Data()
    private var cseq = 0
    private var url = ""
    private var feedback: DispatchSourceTimer?

    // Côté `queue`
    private var timing: UDPSocket?
    private var control: UDPSocket?
    private var audio: UDPSocket?
    private var peer = sockaddr_storage()
    private var dataPort: UInt16 = 0
    private var controlPort: UInt16 = 0
    private var key = SymmetricKey(size: .bits256)
    private var ready = false
    private var stopped = false
    private var sync: DispatchSourceTimer?
    private var pending = Data()
    private var seq = UInt16.random(in: 0...UInt16.max)
    /// Horodatage RTP du prochain paquet.
    private var head: UInt32 = 0
    private let rtpBase = UInt32.random(in: 0...UInt32.max)
    private let clockBase = DispatchTime.now().uptimeNanoseconds
    private let wallBase = Date().timeIntervalSince1970
    private let ssrc = UInt32.random(in: 1...UInt32.max)
    private var counter: UInt64 = 0
    private var first = true
    private var history: [UInt16: Data] = [:]
    private(set) var sentPackets = 0
    private(set) var timingRequests = 0
    private(set) var resendRequests = 0

    init(host: String, port: UInt16 = 7000, latency: Double = 0.5) {
        self.host = host
        self.port = port
        self.latency = latency
    }

    // MARK: - Cycle de vie

    func start(name: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            rtsp.async {
                do { try self.handshake(name: name); c.resume() } catch { self.closeSockets(); c.resume(throwing: error) }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true; ready = false
            sync?.cancel(); sync = nil
        }
        rtsp.async { [self] in
            if channel != nil, !url.isEmpty { _ = try? request("TEARDOWN", url) }
            closeSockets()
        }
    }

    private func closeSockets() {
        feedback?.cancel(); feedback = nil
        eventSource?.cancel(); eventSource = nil
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        channel = nil
        queue.async { [self] in
            sync?.cancel(); sync = nil; ready = false
            timing?.close(); control?.close(); audio?.close()
            timing = nil; control = nil; audio = nil
        }
    }

    // MARK: - Audio

    /// PCM 16 bits stéréo 44,1 kHz petit-boutiste. Les données reçues avant la fin de la connexion sont gardées (2 s au plus).
    func write(_ pcm: Data) {
        queue.async { [self] in
            guard !stopped else { return }
            pending.append(pcm)
            let limit = Int(Self.sampleRate) * 8
            if !ready {
                if pending.count > limit { pending.removeFirst(pending.count - limit) }
                return
            }
            drain()
        }
    }

    /// Pause ou changement de piste : l'enceinte jette tout ce qu'elle n'a pas encore joué.
    func flush() {
        queue.async { [self] in
            pending.removeAll()
            history.removeAll()
            guard ready else { return }
            let s = seq, t = nowRTP
            head = t
            first = true
            rtsp.async { [self] in
                do { _ = try request("FLUSH", url, headers: ["RTP-Info": "seq=\(s);rtptime=\(t)"]) }
                catch { log?("R3 : FLUSH refusé (\(error.localizedDescription))") }
            }
        }
    }

    /// Volume AirPlay (dB : -30…0, -144 = muet). Pendant une session AirPlay, l'enceinte suit ce volume
    /// plutôt que celui réglé par UPnP. Mis en file après la connexion si elle est en cours.
    func setVolume(db: Float) {
        rtsp.async { [self] in
            guard channel != nil, !url.isEmpty else { return }
            let body = Data(String(format: "volume: %.6f\r\n", db).utf8)
            do { try request("SET_PARAMETER", url, body: body, type: "text/parameters") }
            catch { log?("R3 : volume refusé (\(error.localizedDescription))") }
        }
    }

    private var elapsed: Double { Double(DispatchTime.now().uptimeNanoseconds - clockBase) / 1e9 }
    private var nowRTP: UInt32 { rtpBase &+ UInt32(truncatingIfNeeded: Int64(elapsed * Self.sampleRate)) }
    private var ntpNow: UInt64 {
        let t = wallBase + elapsed + 2_208_988_800
        return UInt64(t) << 32 | UInt64((t - floor(t)) * 4_294_967_296)
    }

    private func drain() {
        let bytes = Self.framesPerPacket * 4
        var offset = 0
        // Après un trou (pause, piste suivante), on repart de l'instant présent.
        if pending.count >= bytes, Int32(bitPattern: head &- nowRTP) < 0 { head = nowRTP; first = true }
        while pending.count - offset >= bytes {
            let s = pending.startIndex + offset
            send(Data(pending[s..<s + bytes]))
            offset += bytes
        }
        if offset > 0 { pending = Data(pending.dropFirst(offset)) }
    }

    private func send(_ pcm: Data) {
        if first { sendSync(first: true) }
        var header = Data([0x80, first ? 0xE0 : 0x60])
        header.appendBE(seq)
        header.appendBE(head)
        header.appendBE(ssrc)
        let nonce = withUnsafeBytes(of: counter.littleEndian) { Data($0) }
        guard let box = try? ChaChaPoly.seal(Self.alac(pcm), using: key, nonce: HAPCrypto.nonce(nonce), authenticating: header[4..<12]) else { return }
        let packet = header + box.ciphertext + box.tag + nonce
        audio?.send(packet, to: peer, port: dataPort)
        history[seq] = packet
        history[seq &- 512] = nil
        counter += 1
        seq &+= 1
        head &+= UInt32(Self.framesPerPacket)
        sentPackets += 1
        first = false
    }

    /// Trame ALAC « non compressée » : en-tête de 23 bits, échantillons gros-boutistes, marque de fin.
    static func alac(_ pcm: Data) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(pcm.count + 4)
        var acc: UInt32 = 0, bits = 0
        func put(_ v: UInt32, _ n: Int) {
            acc = acc << n | v
            bits += n
            while bits >= 8 { bits -= 8; out.append(UInt8(truncatingIfNeeded: acc >> bits)) }
            acc &= (1 << bits) - 1
        }
        put(1, 3)  // élément stéréo
        put(0, 4)  // instance
        put(0, 12)
        put(0, 1)  // taille implicite (352)
        put(0, 2)
        put(1, 1)  // non compressé
        pcm.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var i = 0
            while i + 1 < b.count { put(UInt32(b[i + 1]), 8); put(UInt32(b[i]), 8); i += 2 }
        }
        put(7, 3)  // fin
        if bits > 0 { put(0, 8 - bits) }
        return Data(out)
    }

    /// Correspondance horloge ↔ RTP : « à l'instant NTP, l'enceinte joue (RTP − latence) ».
    private func sendSync(first: Bool) {
        let now = nowRTP
        var p = Data([first ? 0x90 : 0x80, 0xD4, 0x00, 0x07])
        p.appendBE(now &- UInt32(latency * Self.sampleRate))
        p.appendBE(ntpNow)
        p.appendBE(now)
        control?.send(p, to: peer, port: controlPort)
    }

    private func answerTiming(_ p: Data, from: sockaddr_storage) {
        guard p.count >= 32 else { return }
        timingRequests += 1
        let received = ntpNow
        var r = Data([0x80, 0xD3, 0x00, 0x07, 0, 0, 0, 0])
        r.append(p.subdata(in: p.startIndex + 24..<p.startIndex + 32))
        r.appendBE(received)
        r.appendBE(ntpNow)
        let b = [UInt8](withUnsafeBytes(of: from) { Data($0) })
        timing?.send(r, to: from, port: UInt16(b[2]) << 8 | UInt16(b[3]))
    }

    private func resend(_ p: Data) {
        let b = [UInt8](p)
        guard b.count >= 8, b[1] & 0x7F == 0x55 else { return }
        resendRequests += 1
        let from = UInt16(b[4]) << 8 | UInt16(b[5]), count = UInt16(b[6]) << 8 | UInt16(b[7])
        for i in 0..<min(count, 128) {
            if let packet = history[from &+ i] { control?.send(Data([0x80, 0xD6, 0x00, 0x01]) + packet, to: peer, port: controlPort) }
        }
    }

    // MARK: - Connexion (file `rtsp`)

    private func handshake(name: String) throws {
        fd = try Self.connect(host, port)
        guard let me = SonosClient.localIP(toward: host) else { throw Failure(errorDescription: "adresse locale introuvable") }
        url = "rtsp://\(me)/\(UInt32.random(in: 1...UInt32.max))"

        // Appairage transitoire (code 3939)
        let hkp = ["X-Apple-HKP": "4"]
        let m1 = TLV8.encode([(.method, Data([0])), (.state, Data([1])), (.flags, Data([0x10]))])
        let m2 = TLV8.decode(try request("POST", "/pair-setup", body: m1, type: "application/octet-stream", headers: hkp))
        guard let salt = m2[TLV8.Tag.salt.rawValue], let b = m2[TLV8.Tag.publicKey.rawValue] else {
            throw Failure(errorDescription: "appairage refusé par l'enceinte")
        }
        let srp = SRPClient.proof(salt: salt, B: b, password: "3939")
        let m3 = TLV8.encode([(.state, Data([3])), (.publicKey, srp.A), (.proof, srp.M1)])
        let m4 = TLV8.decode(try request("POST", "/pair-setup", body: m3, type: "application/octet-stream", headers: hkp))
        guard m4[TLV8.Tag.proof.rawValue] == srp.M2 else { throw Failure(errorDescription: "appairage : preuve incorrecte") }
        channel = HAPChannel(secret: srp.K, salt: "Control-Salt",
                             incomingInfo: "Control-Read-Encryption-Key", outgoingInfo: "Control-Write-Encryption-Key")

        // Sockets UDP : horloge, contrôle, audio
        peer = try Self.address(host)
        let ports: (UInt16, UInt16) = try queue.sync {
            guard let t = UDPSocket(queue: queue), let c = UDPSocket(queue: queue), let a = UDPSocket(queue: queue) else {
                throw Failure(errorDescription: "sockets UDP indisponibles")
            }
            t.onPacket = { [weak self] p, from in self?.answerTiming(p, from: from) }
            c.onPacket = { [weak self] p, _ in self?.resend(p) }
            timing = t; control = c; audio = a
            return (t.port, c.port)
        }

        // SETUP de session
        let id = (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined(separator: ":")
        let session = try plist(request("SETUP", url, body: Self.plistData([
            "deviceID": id, "macAddress": id, "sessionUUID": UUID().uuidString, "name": name,
            "timingProtocol": "NTP", "timingPort": Int(ports.0),
        ]), type: "application/x-apple-binary-plist"))
        if let eventPort = (session["eventPort"] as? NSNumber)?.uint16Value, eventPort > 0 { openEvents(eventPort) }

        // SETUP du flux
        let shk = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let reply = try plist(request("SETUP", url, body: Self.plistData(["streams": [[
            "type": 96, "ct": 2, "audioFormat": 0x40000, "audioMode": "default", "spf": Self.framesPerPacket, "sr": 44100,
            "shk": shk, "controlPort": Int(ports.1), "isMedia": true, "latencyMin": 11025, "latencyMax": 88200,
            "supportsDynamicStreamID": false, "streamConnectionID": Int(UInt32.random(in: 1...UInt32.max)),
        ] as [String: Any]]]), type: "application/x-apple-binary-plist"))
        guard let stream = (reply["streams"] as? [[String: Any]])?.first, let dp = (stream["dataPort"] as? NSNumber)?.uint16Value,
              let cp = (stream["controlPort"] as? NSNumber)?.uint16Value else {
            throw Failure(errorDescription: "SETUP du flux sans ports")
        }
        _ = try request("RECORD", url)

        queue.sync {
            guard !stopped else { return }
            key = SymmetricKey(data: shk)
            dataPort = dp; controlPort = cp
            head = nowRTP
            ready = true
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 1)
            t.setEventHandler { [weak self] in self?.sendSync(first: false) }
            t.resume()
            sync = t
            drain()
        }

        let f = DispatchSource.makeTimerSource(queue: rtsp)
        f.schedule(deadline: .now() + 2, repeating: 2)
        f.setEventHandler { [weak self] in
            guard let self else { return }
            do { try self.request("POST", "/feedback") } catch {
                self.log?("R3 : connexion à l'enceinte perdue (\(error.localizedDescription))")
                self.closeSockets()
            }
        }
        f.resume()
        feedback = f
    }

    /// Canal d'évènements : l'enceinte attend qu'on s'y connecte ; son contenu ne nous sert pas.
    private func openEvents(_ port: UInt16) {
        guard let e = try? Self.connect(host, port) else { return }
        eventFD = e
        let src = DispatchSource.makeReadSource(fileDescriptor: e, queue: rtsp)
        src.setEventHandler { [weak src] in
            var buf = [UInt8](repeating: 0, count: 4096)
            if Darwin.read(e, &buf, buf.count) <= 0 { src?.cancel() }
        }
        src.setCancelHandler { Darwin.close(e) }
        src.resume()
        eventSource = src
    }

    @discardableResult
    private func request(_ method: String, _ path: String, body: Data = Data(), type: String? = nil,
                         headers: [String: String] = [:]) throws -> Data {
        guard fd >= 0 else { throw Failure(errorDescription: "connexion fermée") }
        cseq += 1
        var s = "\(method) \(path) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: AirPlay/381.13\r\nX-Apple-ProtocolVersion: 1\r\nContent-Length: \(body.count)\r\n"
        if let type { s += "Content-Type: \(type)\r\n" }
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        let clear = Data(s.utf8) + body
        let out = channel?.encrypt(clear) ?? clear
        try out.withUnsafeBytes { b in
            var off = 0
            while off < b.count {
                let n = Darwin.write(fd, b.baseAddress! + off, b.count - off)
                guard n > 0 else { throw Failure(errorDescription: "écriture impossible") }
                off += n
            }
        }
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            if let r = plain.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: plain[plain.startIndex..<r.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if plain.distance(from: r.upperBound, to: plain.endIndex) >= length {
                    let end = plain.index(r.upperBound, offsetBy: length)
                    let content = Data(plain[r.upperBound..<end])
                    plain = Data(plain[end...])
                    guard lines[0].contains(" 200") else { throw Failure(errorDescription: "\(method) \(path) → \(lines[0])") }
                    return content
                }
            }
            let n = Darwin.read(fd, &buf, buf.count)
            guard n > 0 else { throw Failure(errorDescription: "\(method) \(path) : pas de réponse") }
            let d = Data(buf[0..<n])
            if let channel {
                guard let p = channel.decrypt(d) else { throw Failure(errorDescription: "trame chiffrée invalide") }
                plain.append(p)
            } else {
                plain.append(d)
            }
        }
    }

    private func plist(_ d: Data) throws -> [String: Any] {
        (try PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] ?? [:]
    }

    private static func plistData(_ d: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0)
    }

    private static func connect(_ host: String, _ port: UInt16) throws -> Int32 {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { throw Failure(errorDescription: "adresse invalide \(host)") }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else {
            Darwin.close(s)
            throw Failure(errorDescription: "pas d'AirPlay à \(host):\(port)")
        }
        return s
    }

    /// Adresse IPv4 « mappée » IPv6, pour les sockets double pile.
    private static func address(_ host: String) throws -> sockaddr_storage {
        var storage = sockaddr_storage()
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, "::ffff:\(host)", &a.sin6_addr) == 1 else { throw Failure(errorDescription: "adresse invalide \(host)") }
        withUnsafeMutableBytes(of: &storage) { dst in withUnsafeBytes(of: a) { dst.copyMemory(from: $0) } }
        return storage
    }
}

nonisolated private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) }
    }
}
