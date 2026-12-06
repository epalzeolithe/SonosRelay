import Foundation
import Network

/// Petit serveur HTTP du réseau local : page de contrôle + API JSON (voir `RelayModel.handleWeb`).
nonisolated final class WebControlServer {
    struct Request { let method: String; let path: String; let query: [String: String]; let headers: [String: String]; let body: Data }
    struct Response {
        var status = 200
        var type = "application/json; charset=utf-8"
        var body = Data()
        static func json(_ obj: Any, status: Int = 200) -> Response {
            Response(status: status, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8))
        }
        static func text(_ s: String, status: Int) -> Response {
            Response(status: status, type: "text/plain; charset=utf-8", body: Data(s.utf8))
        }
    }

    private let queue = DispatchQueue(label: "web.control")
    private var listener: NWListener?
    var handler: ((Request) async -> Response)?
    var log: ((String) -> Void)?

    func start(port: UInt16) {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
                l.newConnectionHandler = { [weak self] c in self?.accept(c) }
                l.stateUpdateHandler = { [weak self] st in
                    if case .failed(let e) = st { self?.log?("Page web : \(e.localizedDescription)") }
                }
                l.start(queue: queue)
                listener = l
            } catch { log?("Page web : \(error.localizedDescription)") }
        }
    }

    func stop() {
        queue.async { [self] in listener?.cancel(); listener = nil }
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, error == nil else { c.cancel(); return }
            var buf = acc
            if let data { buf.append(data) }
            if buf.count > 100_000 { c.cancel(); return }
            if let req = Self.parse(buf) {
                Task {
                    let r = await self.handler?(req) ?? .text("Indisponible", status: 503)
                    self.send(r, on: c, head: req.method == "HEAD")
                }
            } else if done {
                c.cancel()
            } else {
                self.read(c, buf)
            }
        }
    }

    private func send(_ r: Response, on c: NWConnection, head: Bool) {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 415: "Unsupported Media Type", 503: "Service Unavailable"][r.status] ?? "OK"
        let h = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Type: \(r.type)\r\nContent-Length: \(r.body.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        var out = Data(h.utf8)
        if !head { out.append(r.body) }
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    /// nil tant que la requête n'est pas complète.
    private static func parse(_ buf: Data) -> Request? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let body = buf[end.upperBound...]
        guard body.count >= length else { return nil }
        let parts = first[1].split(separator: "?", maxSplits: 1)
        let path = String(parts.first ?? "/")
        var query: [String: String] = [:]
        if parts.count > 1, let items = URLComponents(string: "?" + parts[1])?.queryItems {
            for i in items { query[i.name] = i.value ?? "" }
        }
        return Request(method: String(first[0]), path: path, query: query, headers: headers, body: Data(body.prefix(length)))
    }
}
