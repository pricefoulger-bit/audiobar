import Darwin
import Foundation
import Network

enum PeerAskResult: Equatable, Sendable { case released, unreachable, refused }

struct ParsedRequest: Equatable {
    var method: String
    var path: String
    var secret: String
    var body: Data
}

final class PeerService: @unchecked Sendable {
    private static let crlf = Data([13, 10])
    private static let headerEnd = Data([13, 10, 13, 10])
    private static let reasons = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found"]

    private let queue = DispatchQueue(label: "com.pricefoulger.audiobar.peer")
    private let clientQueue = DispatchQueue(label: "com.pricefoulger.audiobar.peer.clients", attributes: .concurrent)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private(set) var boundPort: UInt16 = 0
    private var secret = ""
    private var onDisconnect: (@Sendable (String) -> Void)?
    private var isPeerAllowed: @Sendable (sockaddr_storage) -> Bool = PeerService.isTailscalePeer

    deinit { stop() }

    @discardableResult
    func start(
        port: UInt16 = AppConfig.port,
        secret: String,
        isPeerAllowed: @escaping @Sendable (sockaddr_storage) -> Bool = PeerService.isTailscalePeer,
        onDisconnect: @escaping @Sendable (String) -> Void
    ) -> Bool {
        stop()
        lock.withLock { self.secret = secret; self.onDisconnect = onDisconnect; self.isPeerAllowed = isPeerAllowed }
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { NSLog("%@", "AudioBar listener failed to open a socket"); return false }
        setOption(fd, SOL_SOCKET, SO_REUSEADDR, Int32(1))
        setOption(fd, IPPROTO_IPV6, IPV6_V6ONLY, Int32(0))

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(port).bigEndian
        addr.sin6_addr = in6addr_any
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            NSLog("%@", "AudioBar listener failed to bind port \(port)")
            close(fd)
            return false
        }
        var actual = sockaddr_in6(), actualLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let ok = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actualLen) }
        } == 0
        let resolvedPort = ok ? UInt16(bigEndian: actual.sin6_port) : port
        lock.withLock { listenFD = fd; boundPort = resolvedPort }
        NSLog("%@", "AudioBar listening on port \(resolvedPort)")
        let thread = Thread { [weak self] in self?.acceptLoop(fd: fd) }
        thread.name = "AudioBar peer"
        thread.start()
        return true
    }

    func stop() {
        let fd = lock.withLock { let old = listenFD; listenFD = -1; boundPort = 0; return old }
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
    }

    static func hostsToTry(for rawHost: String) -> [String] {
        let host = AppConfig.sanitizedHost(rawHost)
        guard !host.isEmpty else { return [] }
        var ipv4 = in_addr()
        if host.contains(":") || host.contains(".") || host.withCString({ inet_pton(AF_INET, $0, &ipv4) == 1 }) {
            return [host]
        }
        return [host, "\(host).local"]
    }

    func askToDisconnect(address: String, peerHost: String, secret: String, port: UInt16 = AppConfig.port, completion: @escaping @Sendable (PeerAskResult) -> Void) {
        let hosts = Self.hostsToTry(for: peerHost)
        let normalized = BluetoothAddress.normalize(address)
        guard !hosts.isEmpty, !secret.isEmpty, !normalized.isEmpty else { completion(.unreachable); return }
        let body = (try? JSONSerialization.data(withJSONObject: ["address": normalized])) ?? Data()
        attempt(hosts: hosts, index: 0, port: port, body: body, secret: secret, completion: completion)
    }

    func handle(client: Int32, peer: sockaddr_storage) {
        let (allowed, expected, disconnect) = lock.withLock { (isPeerAllowed, secret, onDisconnect) }
        guard allowed(peer) else {
            NSLog("%@", "AudioBar rejected a peer outside Tailscale")
            writeResponse(client, 403, "forbidden")
            return
        }
        guard let req = Self.parseRequest(readRequest(client)) else { writeResponse(client, 400, "bad request"); return }
        guard req.method == "POST", req.path == "/disconnect" else { writeResponse(client, 404, "not found"); return }
        guard Self.secretsMatch(req.secret, expected), !expected.isEmpty else { writeResponse(client, 401, "unauthorized"); return }
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let raw = obj["address"] as? String else { writeResponse(client, 400, "bad request"); return }
        let address = BluetoothAddress.normalize(raw)
        guard !address.isEmpty else { writeResponse(client, 400, "bad request"); return }
        if let disconnect { DispatchQueue.main.async { disconnect(address) } }
        writeResponse(client, 200, "ok")
    }

    private func setOption<T>(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: T) {
        var v = value
        withUnsafePointer(to: &v) { _ = setsockopt(fd, level, name, $0, socklen_t(MemoryLayout<T>.size)) }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var peer = sockaddr_storage(), len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
            }
            if client < 0 { if errno == EINTR { continue }; break }
            let captured = peer
            clientQueue.async { [weak self] in
                defer { close(client) }
                guard let self else { return }
                let timeout = timeval(tv_sec: 2, tv_usec: 0)
                self.setOption(client, SOL_SOCKET, SO_RCVTIMEO, timeout)
                self.setOption(client, SOL_SOCKET, SO_SNDTIMEO, timeout)
                self.handle(client: client, peer: captured)
            }
        }
    }

    private func readRequest(_ client: Int32) -> Data {
        var received = Data(), chunk = [UInt8](repeating: 0, count: 2048)
        while received.count < 16 * 1024 {
            let n = chunk.withUnsafeMutableBytes { $0.baseAddress.map { recv(client, $0, 2048, 0) } ?? -1 }
            if n <= 0 { break }
            received.append(contentsOf: chunk.prefix(n))
            if let range = received.range(of: Self.headerEnd) {
                guard let hdr = String(data: received.subdata(in: received.startIndex..<range.lowerBound), encoding: .utf8) else { break }
                let len = Self.contentLength(hdr)
                if len < 0 || len > 8192 || received.endIndex >= range.upperBound + len { break }
            }
        }
        return received
    }

    private func writeResponse(_ client: Int32, _ status: Int, _ message: String) {
        let raw = "HTTP/1.1 \(status) \(Self.reasons[status] ?? "Error")\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(message.utf8.count)\r\nConnection: close\r\n\r\n\(message)"
        Array(raw.utf8).withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < ptr.count {
                let n = send(client, base.advanced(by: sent), ptr.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    static func isTailscalePeer(_ peer: sockaddr_storage) -> Bool {
        var peer = peer
        if peer.ss_family == sa_family_t(AF_INET) {
            return isTailscaleIPv4(withUnsafePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr } })
        }
        if peer.ss_family == sa_family_t(AF_INET6) {
            return isTailscaleIPv6(withUnsafePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr } })
        }
        return false
    }

    static func isTailscaleIPv4(_ address: in_addr) -> Bool {
        let h = UInt32(bigEndian: address.s_addr)
        return ((h >> 24) & 0xff) == 100 && ((h >> 16) & 0xff) >= 64 && ((h >> 16) & 0xff) <= 127
    }

    static func isTailscaleIPv6(_ address: in6_addr) -> Bool {
        let b = withUnsafeBytes(of: address) { Array($0) }
        guard b.count >= 16 else { return false }
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            return b[12] == 100 && b[13] >= 64 && b[13] <= 127
        }
        return b[0] == 0xfd && b[1] == 0x7a
    }

    private func attempt(hosts: [String], index: Int, port: UInt16, body: Data, secret: String, completion: @escaping @Sendable (PeerAskResult) -> Void) {
        guard index < hosts.count else { completion(.unreachable); return }
        post(host: hosts[index], port: port, body: body, secret: secret) { [weak self] result in
            if result == .unreachable { self?.attempt(hosts: hosts, index: index + 1, port: port, body: body, secret: secret, completion: completion) }
            else { completion(result) }
        }
    }

    private func post(host: String, port portNum: UInt16, body: Data, secret: String, completion: @escaping @Sendable (PeerAskResult) -> Void) {
        guard let port = NWEndpoint.Port(rawValue: portNum) else { completion(.unreachable); return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let once = OnceFlag()
        let q = queue
        let finish: @Sendable (PeerAskResult) -> Void = { result in
            q.async { guard once.claim() else { return }; conn.cancel(); completion(result) }
        }
        let payload = Self.requestData(host: host, port: portNum, secret: secret, body: body)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                conn.send(content: payload, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { err in
                    err == nil ? self.receive(conn, Data(), finish) : finish(.unreachable)
                })
            } else if case .failed = state { finish(.unreachable) }
            else if case .cancelled = state { finish(.unreachable) }
        }
        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + 1.5) { finish(.unreachable) }
    }

    private func receive(_ conn: NWConnection, _ buf: Data, _ finish: @escaping @Sendable (PeerAskResult) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, err in
            var buf = buf
            if let data { buf.append(data) }
            if let code = Self.statusCode(in: buf), buf.range(of: Self.crlf) != nil {
                finish(Self.result(forStatus: code)); return
            }
            if done || err != nil {
                finish(Self.statusCode(in: buf).map(Self.result(forStatus:)) ?? .unreachable); return
            }
            self?.receive(conn, buf, finish)
        }
    }

    static func requestData(host: String, port: UInt16 = AppConfig.port, secret: String, body: Data) -> Data {
        let hostHeader = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        let hdr = "POST /disconnect HTTP/1.1\r\nHost: \(hostHeader)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\(AppConfig.secretHeader): \(secret)\r\nConnection: close\r\n\r\n"
        return Data(hdr.utf8) + body
    }

    static func secretsMatch(_ provided: String, _ expected: String) -> Bool {
        let l = Array(provided.utf8), r = Array(expected.utf8)
        guard l.count == r.count, !l.isEmpty else { return false }
        return zip(l, r).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func statusCode(in data: Data) -> Int? {
        guard let line = String(data: data, encoding: .utf8)?.split(separator: "\n", maxSplits: 1).first else { return nil }
        let parts = line.split(separator: " ")
        return parts.count >= 2 ? Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
    }

    static func result(forStatus code: Int) -> PeerAskResult {
        code == 200 ? .released : (code == 401 || code == 403 ? .refused : .unreachable)
    }

    static func parseRequest(_ buffer: Data) -> ParsedRequest? {
        guard let marker = buffer.range(of: headerEnd),
              let header = String(data: buffer.subdata(in: buffer.startIndex..<marker.lowerBound), encoding: .utf8) else { return nil }
        let len = contentLength(header)
        let bodyEnd = marker.upperBound + len
        guard len >= 0, len <= 8192, buffer.endIndex >= bodyEnd,
              let line = header.components(separatedBy: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        return ParsedRequest(
            method: String(parts[0]),
            path: String(parts[1].split(separator: "?").first ?? parts[1]),
            secret: headerValue(header, name: AppConfig.secretHeader),
            body: buffer.subdata(in: marker.upperBound..<bodyEnd)
        )
    }

    private static func contentLength(_ header: String) -> Int {
        let raw = headerValue(header, name: "Content-Length")
        return raw.isEmpty ? 0 : (Int(raw) ?? -1)
    }

    private static func headerValue(_ header: String, name: String) -> String {
        let wanted = name.lowercased()
        for line in header.components(separatedBy: "\r\n") {
            guard let i = line.firstIndex(of: ":") else { continue }
            if line[..<i].trimmingCharacters(in: .whitespaces).lowercased() == wanted {
                return line[line.index(after: i)...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }
}

private final class OnceFlag: @unchecked Sendable {
    private var done = false
    func claim() -> Bool { if done { return false }; done = true; return true }
}
