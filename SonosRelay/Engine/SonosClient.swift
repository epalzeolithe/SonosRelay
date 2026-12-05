import Darwin
import Foundation

nonisolated struct SonosSpeaker: Identifiable, Hashable {
    var name: String
    var ip: String
    var id: String { ip }
}

/// Découverte SSDP et commandes UPnP (AVTransport) des enceintes Sonos.
nonisolated enum SonosClient {
    // MARK: Découverte

    static func discover(timeout: TimeInterval = 3) async -> [SonosSpeaker] {
        let locations = await Task.detached { ssdp(timeout: timeout) }.value
        return await withTaskGroup(of: SonosSpeaker?.self) { group in
            for url in locations {
                group.addTask {
                    guard let host = url.host else { return nil }
                    var name = host
                    if let (data, _) = try? await URLSession.shared.data(from: url),
                       let xml = String(data: data, encoding: .utf8),
                       let r = xml.range(of: "<roomName>"), let e = xml.range(of: "</roomName>"), r.upperBound <= e.lowerBound {
                        name = String(xml[r.upperBound..<e.lowerBound])
                    }
                    return SonosSpeaker(name: name, ip: host)
                }
            }
            var found: [String: SonosSpeaker] = [:]
            for await s in group { if let s { found[s.ip] = s } }
            return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    private static func ssdp(timeout: TimeInterval) -> Set<URL> {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = UInt16(1900).bigEndian; dest.sin_addr.s_addr = inet_addr("239.255.255.250")
        let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: urn:schemas-upnp-org:device:ZonePlayer:1\r\n\r\n"
        func send() {
            msg.withCString { p in
                withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(fd, p, strlen(p), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
        }
        send()
        var out = Set<URL>()
        let end = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 4096)
        var resent = false
        while Date() < end {
            if !resent, end.timeIntervalSinceNow < timeout - 1 { send(); resent = true }
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { continue }
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
                if let url = URL(string: line.dropFirst(9).trimmingCharacters(in: .whitespaces)) { out.insert(url) }
            }
        }
        return out
    }

    // MARK: Adresse locale

    /// Adresse IPv4 de ce Mac sur l'interface qui route vers `remote`.
    static func localIP(toward remote: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(1400).bigEndian
        guard inet_pton(AF_INET, remote, &a.sin_addr) == 1 else { return nil }
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { return nil }
        var me = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &me.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    // MARK: Commandes

    @discardableResult
    static func soap(_ action: String, ip: String, args: [(String, String)]) async throws -> String {
        var req = URLRequest(url: URL(string: "http://\(ip):1400/MediaRenderer/AVTransport/Control")!)
        req.httpMethod = "POST"; req.timeoutInterval = 6
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        let body = args.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="urn:schemas-upnp-org:service:AVTransport:1"><InstanceID>0</InstanceID>\(body)</u:\(action)></s:Body></s:Envelope>
        """.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let text = String(decoding: data, as: UTF8.self)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            throw NSError(domain: "Sonos", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Sonos a refusé \(action) (HTTP \(http.statusCode))"])
        }
        return text
    }

    static func play(uri: String, on ip: String) async throws {
        try await soap("SetAVTransportURI", ip: ip, args: [("CurrentURI", uri), ("CurrentURIMetaData", "")])
        try await soap("Play", ip: ip, args: [("Speed", "1")])
    }

    /// N'arrête l'enceinte que si elle joue encore notre flux.
    static func stopIfPlaying(marker: String, on ip: String) async {
        guard let info = try? await soap("GetMediaInfo", ip: ip, args: []), info.contains(marker) else { return }
        _ = try? await soap("Stop", ip: ip, args: [])
    }
}
