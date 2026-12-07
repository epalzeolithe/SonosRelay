// Test de l'émetteur AirPlay 2 (mode R3) : 4 s de silence (ou d'un la 440 Hz discret avec --tone) vers une enceinte.
//
// cd SonosRelay/Engine && swiftc -O -o /tmp/test_sender SRP.swift SRPClient.swift HAPPairing.swift UDPSocket.swift \
//   SonosClient.swift AirPlay2Sender.swift ../../Scripts/test_sender.swift
// /tmp/test_sender <IPv4> [port] [--tone]
import Foundation

@main
struct TestSender {
    static func main() async {
        let args = CommandLine.arguments.filter { !$0.hasPrefix("--") }
        guard args.count > 1 else { print("usage : test_sender <IPv4> [port] [--tone]"); exit(2) }
        let tone = CommandLine.arguments.contains("--tone")
        let s = AirPlay2Sender(host: args[1], port: args.count > 2 ? UInt16(args[2])! : 7000)
        s.log = { print($0) }
        let t0 = Date()
        do { try await s.start(name: "Test R3") } catch { print("ÉCHEC : \(error.localizedDescription)"); exit(1) }
        print(String(format: "Connecté en %.2f s", Date().timeIntervalSince(t0)))
        var frame = 0
        let start = Date()
        while Date().timeIntervalSince(start) < 4 {
            let due = Int(Date().timeIntervalSince(start) * 44100) + 4410
            var pcm = Data()
            while frame < due {
                let v = tone ? Int16(sin(Double(frame) * 2 * .pi * 440 / 44100) * 1500) : 0
                for _ in 0..<2 { withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) } }
                frame += 1
            }
            s.write(pcm)
            try? await Task.sleep(for: .milliseconds(10))
        }
        s.flush()
        try? await Task.sleep(for: .milliseconds(500))
        print("Paquets envoyés : \(s.sentPackets), requêtes d'horloge : \(s.timingRequests), retransmissions demandées : \(s.resendRequests)")
        s.stop()
        try? await Task.sleep(for: .seconds(1))
    }
}
