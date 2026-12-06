// Émetteur AirPlay 2 de test : appairage transitoire (SRP 3939), canal chiffré, SETUP,
// audio « buffered » chiffré (PCM, la 440 Hz, 3 s), SETRATEANCHORTIME puis TEARDOWN.
//
// swiftc -O -o /tmp/test_airplay2 SonosRelay/Engine/SRP.swift SonosRelay/Engine/HAPPairing.swift Scripts/test_airplay2.swift
// /tmp/test_airplay2 [hôte] [port] [--aac] [--pin]
// --pin : appairage par code (lu dans le journal de l'app) puis pair-verify, comme un iPhone non transitoire.
import AVFoundation
import CryptoKit
import Darwin
import Foundation

@main
struct TestAirPlay2 {
    static var fd: Int32 = -1
    static var channel: HAPChannel?
    static var raw = Data()
    static var plain = Data()
    static var cseq = 0

    static func fail(_ m: String) -> Never { print("ÉCHEC : \(m)"); exit(1) }

    static func connect(_ host: String, _ port: UInt16) -> Int32 {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let ai = res else { fail("résolution de \(host)") }
        let s = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
        guard Darwin.connect(s, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else { fail("connexion \(host):\(port)") }
        return s
    }

    static func writeAll(_ s: Int32, _ d: Data) {
        d.withUnsafeBytes { b in
            var off = 0
            while off < b.count {
                let n = Darwin.write(s, b.baseAddress! + off, b.count - off)
                guard n > 0 else { fail("écriture") }
                off += n
            }
        }
    }

    static func readMore() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { fail("connexion fermée par le récepteur") }
        let d = Data(buf[0..<n])
        if let channel {
            guard let p = channel.decrypt(d) else { fail("trame chiffrée invalide") }
            plain.append(p)
        } else {
            plain.append(d)
        }
    }

    /// Envoie une requête et renvoie (statut, corps).
    @discardableResult
    static func request(_ method: String, _ path: String, body: Data = Data(), type: String? = nil, headers: [String: String] = [:]) -> (String, Data) {
        cseq += 1
        var s = "\(method) \(path) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: AirPlay/test\r\nContent-Length: \(body.count)\r\n"
        if let type { s += "Content-Type: \(type)\r\n" }
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        let out = Data(s.utf8) + body
        writeAll(fd, channel?.encrypt(out) ?? out)
        while true {
            if let r = plain.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: plain[plain.startIndex..<r.lowerBound], as: UTF8.self)
                let len = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                if plain.distance(from: r.upperBound, to: plain.endIndex) >= len {
                    let b = Data(plain[r.upperBound..<plain.index(r.upperBound, offsetBy: len)])
                    plain.removeSubrange(plain.startIndex..<plain.index(r.upperBound, offsetBy: len))
                    let status = head.components(separatedBy: "\r\n")[0]
                    print("  \(method) \(path) → \(status)")
                    return (status, b)
                }
            }
            readMore()
        }
    }

    static func plist(_ d: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0) }
    static func unplist(_ d: Data) -> [String: Any] { (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] ?? [:] }

    /// Côté client SRP-6a : renvoie (A, M1, K) et la preuve serveur attendue.
    static func srpClient(salt: Data, B bData: Data, password: String = "3939") -> (A: Data, M1: Data, K: Data, M2: Data) {
        let mont = SRPServer.mont, n = SRPServer.limbCount, L = SRPServer.length
        let H = SRPServer.H
        let x = H(salt, H(Data("Pair-Setup:\(password)".utf8)))
        let a = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let A = mont.pow(SRPServer.g, a)
        let aBytes = A.bytes(length: L)
        let B = BigUInt(bytes: bData, count: n)
        let u = H(aBytes, Data(count: L - bData.count) + bData)
        let k = BigUInt(bytes: H(SRPServer.nBytes, SRPServer.g.bytes(length: L)), count: n)
        let kv = mont.mulMod(k, mont.pow(SRPServer.g, x))
        let base = mont.addMod(B, BigUInt(limbs: BigUInt.subtract(SRPServer.N.limbs, kv.limbs)))
        // S = base^(a + u·x) = base^a · (base^u)^x
        let S = mont.mulMod(mont.pow(base, a), mont.pow(mont.pow(base, u), x))
        let K = H(S.minimalBytes)
        let hx = Data(zip(H(SRPServer.nBytes), H(Data([5]))).map { $0 ^ $1 })
        let M1 = H(hx, H(Data("Pair-Setup".utf8)), salt, A.minimalBytes, B.minimalBytes, K)
        return (aBytes, M1, K, H(A.minimalBytes, M1, K))
    }

    /// 3 s de la 440 Hz en PCM 16 bits entrelacé (petit-boutiste).
    static func tone(frames: Int) -> [Int16] {
        (0..<frames).flatMap { f -> [Int16] in
            let v = Int16(sin(Double(f) * 2 * .pi * 440 / 44100) * 8000)
            return [v, v]
        }
    }

    /// Encode en trames AAC-LC brutes de 1024 échantillons.
    static func aacPackets(_ samples: [Int16]) -> [Data] {
        let pcmFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 2, interleaved: true)!
        var asbd = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 2,
                                               mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        let aacFmt = AVAudioFormat(streamDescription: &asbd)!
        let conv = AVAudioConverter(from: pcmFmt, to: aacFmt)!
        let frames = samples.count / 2
        let input = AVAudioPCMBuffer(pcmFormat: pcmFmt, frameCapacity: AVAudioFrameCount(frames))!
        input.frameLength = AVAudioFrameCount(frames)
        samples.withUnsafeBufferPointer { input.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        var given = false, out: [Data] = []
        while true {
            let buf = AVAudioCompressedBuffer(format: aacFmt, packetCapacity: 8, maximumPacketSize: conv.maximumOutputPacketSize)
            let status = conv.convert(to: buf, error: nil) { _, st in
                if given { st.pointee = .endOfStream; return nil }
                given = true; st.pointee = .haveData; return input
            }
            for i in 0..<Int(buf.packetCount) {
                let d = buf.packetDescriptions![i]
                out.append(Data(bytes: buf.data + Int(d.mStartOffset), count: Int(d.mDataByteSize)))
            }
            if status == .endOfStream || status == .error { break }
        }
        return out
    }

    /// Dernier code affiché par l'app, lu dans le journal unifié.
    static func pinFromLog() -> String {
        Thread.sleep(forTimeInterval: 1)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["show", "--last", "30s", "--style", "compact", "--predicate", "eventMessage CONTAINS \"Code d'appairage AirPlay\""]
        let pipe = Pipe(); p.standardOutput = pipe
        try! p.run(); p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let line = out.split(separator: "\n").last(where: { $0.contains("[SonosRelay] Code d'appairage") }) else { fail("code introuvable dans le journal") }
        return String(line.suffix(4))
    }

    /// Appairage par code (M1–M6) puis pair-verify (M1–M4) ; renvoie le secret du canal.
    static func pinPairing() -> Data {
        request("POST", "/pair-pin-start")
        let pin = pinFromLog()
        print("  code lu : \(pin)")
        let m1 = TLV8.encode([(.method, Data([0])), (.state, Data([1]))])
        let m2 = TLV8.decode(request("POST", "/pair-setup", body: m1, type: "application/octet-stream").1)
        guard let salt = m2[TLV8.Tag.salt.rawValue], let B = m2[TLV8.Tag.publicKey.rawValue] else { fail("M2") }
        let srp = srpClient(salt: salt, B: B, password: pin)
        let m3 = TLV8.encode([(.state, Data([3])), (.publicKey, srp.A), (.proof, srp.M1)])
        guard TLV8.decode(request("POST", "/pair-setup", body: m3, type: "application/octet-stream").1)[TLV8.Tag.proof.rawValue] == srp.M2 else { fail("M4") }

        // M5/M6 : échange des clés longue durée
        let ltsk = Curve25519.Signing.PrivateKey()
        let myID = Data("test-controller".utf8)
        let ck = HAPCrypto.hkdf(srp.K, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
        let sig = try! ltsk.signature(for: ck.withUnsafeBytes { Data($0) } + myID + ltsk.publicKey.rawRepresentation)
        let encKey = HAPCrypto.hkdf(srp.K, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        let sub = TLV8.encode([(.identifier, myID), (.publicKey, ltsk.publicKey.rawRepresentation), (.signature, sig)])
        let m5 = TLV8.encode([(.state, Data([5])), (.encryptedData, HAPCrypto.seal(sub, key: encKey, nonce: "PS-Msg05")!)])
        let m6 = TLV8.decode(request("POST", "/pair-setup", body: m5, type: "application/octet-stream").1)
        guard let enc6 = m6[TLV8.Tag.encryptedData.rawValue], let plain6 = HAPCrypto.open(enc6, key: encKey, nonce: "PS-Msg06") else { fail("M6") }
        let acc = TLV8.decode(plain6)
        guard let accID = acc[TLV8.Tag.identifier.rawValue], let accPKData = acc[TLV8.Tag.publicKey.rawValue],
              let accSig = acc[TLV8.Tag.signature.rawValue], let accPK = try? Curve25519.Signing.PublicKey(rawRepresentation: accPKData) else { fail("M6 incomplet") }
        let ak = HAPCrypto.hkdf(srp.K, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
        guard accPK.isValidSignature(accSig, for: ak.withUnsafeBytes { Data($0) } + accID + accPKData) else { fail("signature M6") }
        print("  appairage par code réussi (accessoire \(String(decoding: accID, as: UTF8.self)))")

        // Pair-verify
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let ephPub = eph.publicKey.rawRepresentation
        let v2 = TLV8.decode(request("POST", "/pair-verify", body: TLV8.encode([(.state, Data([1])), (.publicKey, ephPub)]), type: "application/octet-stream").1)
        guard let accEph = v2[TLV8.Tag.publicKey.rawValue], let enc2 = v2[TLV8.Tag.encryptedData.rawValue],
              let shared = try? eph.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: accEph)) else { fail("vérification M2") }
        let secret = HAPCrypto.raw(shared)
        let vk = HAPCrypto.hkdf(secret, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        guard let p2 = HAPCrypto.open(enc2, key: vk, nonce: "PV-Msg02") else { fail("vérification M2 illisible") }
        let t2 = TLV8.decode(p2)
        guard let s2 = t2[TLV8.Tag.signature.rawValue], accPK.isValidSignature(s2, for: accEph + accID + ephPub) else { fail("signature vérification M2") }
        let s3 = try! ltsk.signature(for: ephPub + myID + accEph)
        let sub3 = TLV8.encode([(.identifier, myID), (.signature, s3)])
        let v3 = TLV8.encode([(.state, Data([3])), (.encryptedData, HAPCrypto.seal(sub3, key: vk, nonce: "PV-Msg03")!)])
        let v4 = TLV8.decode(request("POST", "/pair-verify", body: v3, type: "application/octet-stream").1)
        guard v4[TLV8.Tag.state.rawValue] == Data([4]), v4[TLV8.Tag.error.rawValue] == nil else { fail("vérification M4") }
        print("  vérification réussie")
        return secret
    }

    static func main() {
        let args = CommandLine.arguments.filter { !$0.hasPrefix("--") }
        let aac = CommandLine.arguments.contains("--aac")
        let usePIN = CommandLine.arguments.contains("--pin")
        let host = args.count > 1 ? args[1] : "127.0.0.1"
        let port = args.count > 2 ? UInt16(args[2])! : 7100
        fd = connect(host, port)
        print("Connecté à \(host):\(port)")

        let (_, infoBody) = request("GET", "/info")
        let info = unplist(infoBody)
        print("  nom : \(info["name"] ?? "?"), features : \(info["features"] ?? "?")")

        let secret: Data
        if usePIN { secret = pinPairing() } else {
        // Pair-setup transitoire
        let m1 = TLV8.encode([(.method, Data([0])), (.state, Data([1])), (.flags, Data([0x10]))])
        let (_, m2Body) = request("POST", "/pair-setup", body: m1, type: "application/octet-stream", headers: ["X-Apple-HKP": "4"])
        let m2 = TLV8.decode(m2Body)
        guard let salt = m2[TLV8.Tag.salt.rawValue], let B = m2[TLV8.Tag.publicKey.rawValue] else { fail("M2 sans sel ni clé") }
        let srp = srpClient(salt: salt, B: B)
        let m3 = TLV8.encode([(.state, Data([3])), (.publicKey, srp.A), (.proof, srp.M1)])
        let (_, m4Body) = request("POST", "/pair-setup", body: m3, type: "application/octet-stream", headers: ["X-Apple-HKP": "4"])
        guard TLV8.decode(m4Body)[TLV8.Tag.proof.rawValue] == srp.M2 else { fail("preuve serveur M2 incorrecte") }
        print("  appairage SRP réussi")
        secret = srp.K
        }
        channel = HAPChannel(secret: secret, salt: "Control-Salt",
                             incomingInfo: "Control-Read-Encryption-Key", outgoingInfo: "Control-Write-Encryption-Key")

        // SETUP de session puis de flux
        let (_, s1) = request("SETUP", "rtsp://\(host)/1", body: plist(["timingProtocol": "PTP", "name": "Émetteur de test"]),
                              type: "application/x-apple-binary-plist")
        print("  session : \(unplist(s1))")
        let shk = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let (_, s2) = request("SETUP", "rtsp://\(host)/1", body: plist(["streams": [[
            "type": 103, "ct": aac ? 4 : 1, "spf": aac ? 1024 : 352, "sr": 44100, "shk": shk, "audioFormat": 0x400,
        ]]]), type: "application/x-apple-binary-plist")
        guard let stream = (unplist(s2)["streams"] as? [[String: Any]])?.first,
              let dataPort = (stream["dataPort"] as? NSNumber)?.uint16Value else { fail("SETUP sans dataPort") }
        print("  flux : \(stream)")
        request("RECORD", "rtsp://\(host)/1")

        // 3 s de la 440 Hz, envoyés d'un coup (mode buffered)
        let data = connect(host, dataPort)
        let key = SymmetricKey(data: shk)
        let spf = aac ? 1024 : 352
        let samples = tone(frames: 44100 * 3)
        let payloads: [Data] = aac ? aacPackets(samples) : stride(from: 0, to: samples.count - 2 * spf, by: 2 * spf).map { start in
            var d = Data(capacity: spf * 4)
            for v in samples[start..<start + 2 * spf] { withUnsafeBytes(of: UInt16(bitPattern: v).bigEndian) { d.append(contentsOf: $0) } }
            return d
        }
        let packets = payloads.count
        for i in 0..<packets {
            let ts = UInt32(i * spf)
            var header = Data([0x80, UInt8((i >> 16) & 255), UInt8((i >> 8) & 255), UInt8(i & 255)])
            header.append(contentsOf: [UInt8(ts >> 24), UInt8((ts >> 16) & 255), UInt8((ts >> 8) & 255), UInt8(ts & 255), 0, 0, 0, 1])
            let pcm = payloads[i]
            let nonce8 = withUnsafeBytes(of: UInt64(i).littleEndian) { Data($0) }
            let box = try! ChaChaPoly.seal(pcm, using: key, nonce: HAPCrypto.nonce(nonce8), authenticating: header[4..<12])
            let packet = header + box.ciphertext + box.tag + nonce8
            let len = packet.count + 2
            writeAll(data, Data([UInt8(len >> 8), UInt8(len & 255)]) + packet)
        }
        print("  \(packets) paquets \(aac ? "AAC" : "PCM") envoyés")
        request("SETRATEANCHORTIME", "rtsp://\(host)/1", body: plist(["rate": 1, "rtpTime": 0]), type: "application/x-apple-binary-plist")
        request("SET_PARAMETER", "rtsp://\(host)/1", body: Data("volume: -10.0\r\n".utf8), type: "text/parameters")
        Thread.sleep(forTimeInterval: 3.5)
        request("TEARDOWN", "rtsp://\(host)/1", body: plist(["streams": [["type": 103]]]), type: "application/x-apple-binary-plist")
        request("TEARDOWN", "rtsp://\(host)/1")
        print("Terminé")
    }
}
