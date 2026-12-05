import Darwin
import Foundation

/// Socket UDP double pile (IPv4 + IPv6) lu par un DispatchSource.
nonisolated final class UDPSocket {
    private var fd: Int32
    private var source: DispatchSourceRead?
    private(set) var port: UInt16 = 0
    /// (données, adresse de l'émetteur)
    var onPacket: ((Data, sockaddr_storage) -> Void)?

    init?(queue: DispatchQueue) {
        fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var off: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        var big: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_addr = in6addr_any
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard ok == 0 else { Darwin.close(fd); return nil }
        var bound = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: bound.sin6_port)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        let descriptor = fd
        src.setCancelHandler { Darwin.close(descriptor) }
        source = src
        src.resume()
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            var from = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, MSG_DONTWAIT, $0, &len)
                }
            }
            if n <= 0 { return }
            onPacket?(Data(buf[0..<n]), from)
        }
    }

    /// Envoie `data` à l'adresse `to` en remplaçant son port.
    func send(_ data: Data, to: sockaddr_storage, port newPort: UInt16) {
        var dest = to
        withUnsafeMutablePointer(to: &dest) { p in
            if p.pointee.ss_family == sa_family_t(AF_INET6) {
                p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = newPort.bigEndian }
            } else {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = newPort.bigEndian }
            }
        }
        let length = socklen_t(dest.ss_len)
        data.withUnsafeBytes { raw in
            withUnsafePointer(to: &dest) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(fd, raw.baseAddress, raw.count, 0, $0, length)
                }
            }
        }
    }

    func close() {
        onPacket = nil
        source?.cancel()
        source = nil
    }
}
