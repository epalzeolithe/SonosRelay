import Foundation
import Network

/// Relais : PCM → ffmpeg (MP3) → serveur HTTP lu par les enceintes Sonos.
/// Sans ffmpeg, le PCM est servi tel quel en WAV (flux infini).
nonisolated final class RelayStreamer {
    static let port: UInt16 = 8090

    private let queue = DispatchQueue(label: "relay.streamer")
    private let writeQueue = DispatchQueue(label: "relay.ffmpeg.write", qos: .userInitiated)
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var process: Process?
    private var stdin: FileHandle?
    private var pipes: [Pipe] = []
    private var backlog = 0
    private var written = 0
    private var produced = 0
    private let lock = NSLock()
    private var enabled = false
    var log: ((String) -> Void)?

    static let ffmpegPath: String? = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    var usesMP3: Bool { Self.ffmpegPath != nil }
    var streamPath: String { usesMP3 ? "/airplay.mp3" : "/airplay.wav" }

    var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    func startHTTP() throws {
        guard listener == nil else { return }
        let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: Self.port)!)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        listener = l
    }

    func stopHTTP() {
        endSession()
        queue.async { [self] in
            listener?.cancel(); listener = nil
        }
    }

    private func accept(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.queue.async { self?.clients[id] = nil }
            default: break
            }
        }
        c.start(queue: queue)
        // On lit la requête (GET/HEAD) puis on répond.
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data else { c.cancel(); return }
            let req = String(decoding: data, as: UTF8.self)
            let isHead = req.hasPrefix("HEAD")
            guard req.hasPrefix("GET") || isHead else { c.cancel(); return }
            let type = self.usesMP3 ? "audio/mpeg" : "audio/wav"
            let head = "HTTP/1.0 200 OK\r\nContent-Type: \(type)\r\nicy-name: SonosRelay\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
            var out = Data(head.utf8)
            if !isHead, !self.usesMP3 { out.append(Self.wavHeader) }
            c.send(content: out, completion: .contentProcessed { _ in })
            if isHead { c.cancel() } else { self.clients[id] = c }
        }
    }

    static var wavHeader: Data {
        var d = Data("RIFF".utf8)
        func le32(_ x: UInt32) { d.append(contentsOf: [UInt8(x & 255), UInt8((x >> 8) & 255), UInt8((x >> 16) & 255), UInt8(x >> 24)]) }
        func le16(_ x: UInt16) { d.append(contentsOf: [UInt8(x & 255), UInt8(x >> 8)]) }
        le32(0xFFFF_FFFF); d.append(Data("WAVEfmt ".utf8)); le32(16); le16(1); le16(2); le32(44100); le32(176_400); le16(4); le16(16)
        d.append(Data("data".utf8)); le32(0xFFFF_FFFF)
        return d
    }

    // MARK: Session

    func beginSession() {
        queue.async { [self] in
            stopProcess()
            guard isEnabled else { return }
            guard let path = Self.ffmpegPath else { log?("ffmpeg absent : flux WAV (non compressé) vers Sonos"); return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["-hide_banner", "-loglevel", "error", "-fflags", "nobuffer", "-probesize", "32", "-analyzeduration", "0",
                           "-f", "s16le", "-ar", "44100", "-ac", "2", "-i", "pipe:0",
                           "-codec:a", "libmp3lame", "-b:a", "256k", "-flush_packets", "1", "-f", "mp3", "pipe:1"]
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let chunk = h.availableData
                guard let self else { return }
                if chunk.isEmpty { h.readabilityHandler = nil; return }
                self.queue.async { self.broadcast(chunk) }
            }
            do { try p.run() } catch { log?("ffmpeg : \(error.localizedDescription)"); return }
            process = p; pipes = [inPipe, outPipe]; stdin = inPipe.fileHandleForWriting; backlog = 0
        }
    }

    func endSession() { queue.async { [self] in endSessionLocked() } }

    private func stopProcess() {
        if process != nil { log?("Relais : \(written) octets PCM envoyés à ffmpeg, \(produced) octets produits, \(clients.count) client(s)") }
        written = 0; produced = 0
        try? stdin?.close(); stdin = nil
        process?.terminate(); process = nil; pipes = []
    }

    private func endSessionLocked() {
        stopProcess()
        for c in clients.values { c.cancel() }
        clients.removeAll()
    }

    func write(_ pcm: Data) {
        guard isEnabled else { return }
        queue.async { [self] in
            if usesMP3 {
                guard let stdin, backlog < 2_000_000 else { return }
                backlog += pcm.count; written += pcm.count
                // Écriture hors de la file pour ne pas bloquer le réseau si ffmpeg ralentit.
                writeQueue.async {
                    do { try stdin.write(contentsOf: pcm) } catch { self.log?("Écriture ffmpeg : \(error.localizedDescription)") }
                    self.queue.async { self.backlog -= pcm.count }
                }
            } else {
                broadcast(pcm)
            }
        }
    }

    private func broadcast(_ chunk: Data) {
        produced += chunk.count
        for (id, c) in clients {
            c.send(content: chunk, completion: .contentProcessed { [weak self] err in
                if err != nil { self?.queue.async { self?.clients[id] = nil } }
            })
        }
    }
}
