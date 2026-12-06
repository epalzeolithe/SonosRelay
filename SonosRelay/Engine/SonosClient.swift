import Darwin
import Foundation

/// Un groupe Sonos (zone) : on joue toujours sur son coordinateur, qui synchronise les autres membres.
nonisolated struct SonosSpeaker: Identifiable, Hashable {
    var name: String
    /// Adresse du coordinateur du groupe.
    var ip: String
    /// UUID du coordinateur : identifiant stable du groupe (l'adresse IP peut changer).
    var uuid: String
    var id: String { uuid }
}

/// Découverte SSDP et commandes UPnP (AVTransport) des enceintes Sonos.
nonisolated enum SonosClient {
    // MARK: Découverte

    /// Renvoie les groupes Sonos (et non les enceintes individuelles), d'après la topologie des zones.
    static func discover(timeout: TimeInterval = 3) async -> [SonosSpeaker] {
        let hosts = await Task.detached { ssdp(timeout: timeout) }.value.compactMap(\.host)
        // Toutes les enceintes connaissent la topologie complète : la première qui répond suffit.
        for host in Set(hosts) {
            if let groups = try? await groups(via: host), !groups.isEmpty {
                return groups.map(\.speaker).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
        return []
    }

    /// Adresse du coordinateur du groupe auquel appartient l'enceinte `ip` (elle-même si la topologie est illisible).
    static func coordinatorIP(for ip: String) async -> String {
        guard let groups = try? await groups(via: ip) else { return ip }
        return groups.first { $0.memberIPs.contains(ip) }?.speaker.ip ?? ip
    }

    fileprivate struct Group { var speaker: SonosSpeaker; var memberIPs: [String] }

    private static func groups(via ip: String) async throws -> [Group] {
        let resp = try await soap("GetZoneGroupState", ip: ip, service: "ZoneGroupTopology", path: "/ZoneGroupTopology/Control", args: [])
        guard let state = XMLText.value(of: "ZoneGroupState", in: Data(resp.utf8)) else { return [] }
        return ZoneGroupParser.parse(Data(state.utf8))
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
    static func soap(_ action: String, ip: String, service: String = "AVTransport", path: String = "/MediaRenderer/AVTransport/Control",
                     args: [(String, String)]) async throws -> String {
        var req = URLRequest(url: URL(string: "http://\(ip):1400\(path)")!)
        req.httpMethod = "POST"; req.timeoutInterval = 6
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:\(service):1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        let instance = service == "AVTransport" ? "<InstanceID>0</InstanceID>" : ""
        let body = args.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="urn:schemas-upnp-org:service:\(service):1">\(instance)\(body)</u:\(action)></s:Body></s:Envelope>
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

    /// Position de lecture (s) et état du transport, pour mesurer la latence.
    static func playbackState(on ip: String) async -> (state: String, position: Double)? {
        guard let t = try? await soap("GetTransportInfo", ip: ip, args: []),
              let p = try? await soap("GetPositionInfo", ip: ip, args: []) else { return nil }
        func tag(_ name: String, _ s: String) -> String? {
            guard let a = s.range(of: "<\(name)>"), let b = s.range(of: "</\(name)>", range: a.upperBound..<s.endIndex) else { return nil }
            return String(s[a.upperBound..<b.lowerBound])
        }
        let parts = (tag("RelTime", p) ?? "").split(separator: ":").compactMap { Double($0) }
        let pos = parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : 0
        return (tag("CurrentTransportState", t) ?? "?", pos)
    }

    /// Volume du groupe entier (0–100), à envoyer au coordinateur.
    static func setGroupVolume(_ volume: Int, on ip: String) async throws {
        try await soap("SetGroupVolume", ip: ip, service: "GroupRenderingControl", path: "/MediaRenderer/GroupRenderingControl/Control",
                       args: [("InstanceID", "0"), ("DesiredVolume", String(volume))])
    }

    /// Volume actuel du groupe (0–100), lu sur le coordinateur.
    static func groupVolume(on ip: String) async -> Int? {
        guard let r = try? await soap("GetGroupVolume", ip: ip, service: "GroupRenderingControl",
                                      path: "/MediaRenderer/GroupRenderingControl/Control", args: []),
              let a = r.range(of: "<CurrentVolume>"), let b = r.range(of: "</CurrentVolume>", range: a.upperBound..<r.endIndex)
        else { return nil }
        return Int(r[a.upperBound..<b.lowerBound])
    }

    /// N'arrête l'enceinte que si elle joue encore notre flux.
    static func stopIfPlaying(marker: String, on ip: String) async {
        guard let info = try? await soap("GetMediaInfo", ip: ip, args: []), info.contains(marker) else { return }
        _ = try? await soap("Stop", ip: ip, args: [])
    }
}

/// Extrait le texte (déséchappé) d'un élément XML.
nonisolated private final class XMLText: NSObject, XMLParserDelegate {
    private let name: String
    private var inside = false
    private var text = ""
    private var found = false

    private init(name: String) { self.name = name }

    static func value(of name: String, in data: Data) -> String? {
        let d = XMLText(name: name)
        let p = XMLParser(data: data)
        p.delegate = d
        p.parse()
        return d.found ? d.text : nil
    }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if e == name { inside = true; found = true }
    }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        if e == name { inside = false; parser.abortParsing() }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if inside { text += string } }
}

/// Lit `<ZoneGroups><ZoneGroup Coordinator=…><ZoneGroupMember UUID=… Location=… ZoneName=…/>…`.
nonisolated private final class ZoneGroupParser: NSObject, XMLParserDelegate {
    private struct Member { var uuid: String, ip: String, name: String }
    private var groups: [(coordinator: String, members: [Member])] = []

    static func parse(_ data: Data) -> [SonosClient.Group] {
        let d = ZoneGroupParser()
        let p = XMLParser(data: data)
        p.delegate = d
        p.parse()
        return d.groups.compactMap { g in
            guard let coord = g.members.first(where: { $0.uuid == g.coordinator }) else { return nil }
            // Coordinateur en premier, puis les autres pièces par ordre alphabétique.
            // Paires stéréo et satellites partagent le nom de la pièce : chaque nom n'apparaît qu'une fois.
            let others = Set(g.members.map(\.name)).subtracting([coord.name])
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            let names = [coord.name] + others
            return SonosClient.Group(speaker: SonosSpeaker(name: names.joined(separator: " + "), ip: coord.ip, uuid: coord.uuid),
                                     memberIPs: g.members.map(\.ip))
        }
    }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch e {
        case "ZoneGroup":
            groups.append((a["Coordinator"] ?? "", []))
        case "ZoneGroupMember":
            // Les éléments « Satellite » (enceintes surround, caisson) sont ignorés, comme les membres invisibles (Boost, Bridge).
            guard !groups.isEmpty, a["Invisible"] != "1", let uuid = a["UUID"],
                  let host = a["Location"].flatMap(URL.init(string:))?.host else { return }
            groups[groups.count - 1].members.append(Member(uuid: uuid, ip: host, name: a["ZoneName"] ?? host))
        default: break
        }
    }
}
