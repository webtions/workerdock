import Foundation
import Network

/// Where a project address points, as the proxy sees it.
struct LocalRoute: Equatable {
    /// Port of the project's dev server, or nil when the project isn't running.
    var port: Int?
    var title: String
}

/// The reverse proxy behind clean addresses. Listens on loopback only:
/// https on `httpsPort`, http on `httpPort` (macOS hands ports 443 and 80 to these after setup).
/// Each request is sent to the project's dev server by host name; WebSocket upgrades (live reload)
/// become a plain two-way pipe.
final class LocalProxy: @unchecked Sendable {
    static let httpsPort: UInt16 = 47443
    static let httpPort: UInt16 = 47080

    private let queue = DispatchQueue(label: "dev.workerdock.proxy")
    private let tlsPort: UInt16
    private let plainPort: UInt16

    init(httpsPort: UInt16 = LocalProxy.httpsPort, httpPort: UInt16 = LocalProxy.httpPort) {
        tlsPort = httpsPort
        plainPort = httpPort
    }
    private var https: NWListener?
    private var http: NWListener?
    private let lock = NSLock()
    private var routes: [String: LocalRoute] = [:]
    private var tld = "test"

    /// Replaces the name → route table. `names` are host names without the TLD, lowercased.
    func update(routes: [String: LocalRoute], tld: String) {
        lock.lock(); self.routes = routes; self.tld = tld; lock.unlock()
    }

    func route(forHost host: String) -> (name: String, route: LocalRoute?, tld: String) {
        lock.lock(); defer { lock.unlock() }
        let bare = host.split(separator: ":").first.map(String.init)?.lowercased() ?? ""
        let suffix = "." + tld
        let name = bare.hasSuffix(suffix) ? String(bare.dropLast(suffix.count)) : bare
        return (name, routes[name], tld)
    }

    var isRunning: Bool { https != nil }

    /// Starts serving with this certificate. When already running, the https listener is replaced: the old
    /// one is closed and the new one opens as soon as the port is free (a few milliseconds), so the bind
    /// never fails with "address in use". The plain-http listener keeps running.
    func start(identity: SecIdentity) throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity)!)
        // HTTP/1.1 only: each request's Host is read and rewritten here.
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let tlsParams = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if http == nil { http = try listener(NWParameters.tcp, port: plainPort, secure: false) }
        guard let old = https else {
            https = try listener(tlsParams, port: tlsPort, secure: true)
            return
        }
        // Stands in until the replacement exists, so isRunning stays true.
        let generation = UUID()
        pendingSwap = generation
        old.stateUpdateHandler = { [weak self] state in
            guard case .cancelled = state, let self else { return }
            DispatchQueue.main.async {
                guard self.pendingSwap == generation else { return }
                self.https = try? self.listener(tlsParams, port: self.tlsPort, secure: true)
            }
        }
        old.cancel()
    }
    private var pendingSwap: UUID?

    func stop() {
        pendingSwap = nil
        https?.cancel(); https = nil
        http?.cancel(); http = nil
    }

    private func listener(_ params: NWParameters, port: UInt16, secure: Bool) throws -> NWListener {
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            ProxySession(client: conn, proxy: self, secure: secure, queue: self.queue).start()
        }
        l.start(queue: queue)
        return l
    }
}

/// One browser connection. Reads request heads one by one (keep-alive), forwards bodies by
/// Content-Length or chunked encoding, and pipes responses back untouched.
private final class ProxySession {
    private let client: NWConnection
    private weak var proxy: LocalProxy?
    private let secure: Bool
    private let queue: DispatchQueue
    private var upstream: NWConnection?
    private var upstreamPort: Int?
    private var buffer = Data()
    private enum State { case head, body(Int), chunked(ChunkReader), tunnel }
    private var state: State = .head
    private var closed = false

    init(client: NWConnection, proxy: LocalProxy, secure: Bool, queue: DispatchQueue) {
        self.client = client; self.proxy = proxy; self.secure = secure; self.queue = queue
    }

    func start() {
        client.stateUpdateHandler = { [self] s in
            if case .failed = s { close() }
            if case .cancelled = s { close() }
        }
        client.start(queue: queue)
        readClient()
    }

    private func readClient() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, done, error in
            if let data, !data.isEmpty { buffer.append(data); process() }
            if done || error != nil { finishClient() } else if !closed { readClient() }
        }
    }

    /// Browser closed its side: let the upstream finish sending, then close.
    private func finishClient() {
        if let upstream { upstream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
        else { close() }
    }

    private func process() {
        while !closed {
            switch state {
            case .tunnel:
                guard !buffer.isEmpty else { return }
                sendUpstream(buffer); buffer.removeAll()
                return
            case .body(let remaining):
                guard !buffer.isEmpty else { return }
                let n = min(remaining, buffer.count)
                sendUpstream(buffer.prefix(n)); buffer.removeFirst(n)
                state = remaining - n == 0 ? .head : .body(remaining - n)
                if case .body = state { return }
            case .chunked(let reader):
                guard !buffer.isEmpty else { return }
                let (used, finished) = reader.consume(buffer)
                sendUpstream(buffer.prefix(used)); buffer.removeFirst(used)
                if finished { state = .head } else { return }
            case .head:
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if buffer.count > 64 * 1024 { respond(431, "Request headers too large."); close() }
                    return
                }
                let headData = buffer[..<end.upperBound]
                buffer.removeSubrange(..<end.upperBound)
                guard handleHead(String(decoding: headData, as: UTF8.self)) else { return }
            }
        }
    }

    /// Returns false when the request was answered here (error page, redirect) or the session closed.
    private func handleHead(_ head: String) -> Bool {
        var lines = head.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        guard !lines.isEmpty, let proxy else { close(); return false }
        let requestLine = lines.removeFirst()
        var headers = lines.map { line -> (String, String) in
            guard let i = line.firstIndex(of: ":") else { return (line, "") }
            return (String(line[..<i]), line[line.index(after: i)...].trimmingCharacters(in: .whitespaces))
        }
        func value(_ name: String) -> String? { headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1 }
        let host = value("Host") ?? ""
        let (name, route, tld) = proxy.route(forHost: host)
        let path = requestLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

        if !secure {
            // Plain http: send the browser to https, which is where cookies and the certificate live.
            respond(301, "Moved", headers: [("Location", "https://\(host.split(separator: ":").first ?? "")\(path)")])
            return false
        }
        guard let route else {
            respond(404, Self.page(title: "No project at \(host)",
                                   body: "WorkerDock has no project named “\(name)”. Check the address in the project's Settings tab."))
            return false
        }
        guard let port = route.port else {
            respond(503, Self.page(title: "\(route.title) isn't running",
                                   body: "Start \(route.title) in WorkerDock, then reload this page."))
            return false
        }

        // Dev servers such as Vite only answer to localhost names, so .test requests are passed on as
        // localhost; the address the browser used goes along in X-Forwarded-Host.
        headers.removeAll { ["host", "x-forwarded-host", "x-forwarded-proto", "x-forwarded-for"].contains($0.0.lowercased()) }
        let upstreamHost = tld == "localhost" ? host.split(separator: ":").first.map(String.init) ?? host : "localhost:\(port)"
        var out = requestLine + "\r\nHost: \(upstreamHost)\r\n"
        out += "X-Forwarded-Host: \(host)\r\nX-Forwarded-Proto: https\r\nX-Forwarded-For: 127.0.0.1\r\n"
        for (k, v) in headers { out += "\(k): \(v)\r\n" }
        out += "\r\n"

        if upstream == nil || upstreamPort != port { connectUpstream(port) }
        sendUpstream(Data(out.utf8))

        if value("Upgrade") != nil { state = .tunnel }
        else if value("Transfer-Encoding")?.lowercased().contains("chunked") == true { state = .chunked(ChunkReader()) }
        else if let len = value("Content-Length").flatMap(Int.init), len > 0 { state = .body(len) }
        else { state = .head }
        return true
    }

    private func connectUpstream(_ port: Int) {
        upstream?.cancel()
        // "localhost" lets Network.framework try both 127.0.0.1 and ::1: Vite often listens on ::1 only.
        let conn = NWConnection(host: "localhost", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        upstream = conn
        upstreamPort = port
        conn.stateUpdateHandler = { [weak self, weak conn] s in
            guard let self, let conn, conn === self.upstream else { return }
            // A refused connection waits and retries forever; answer the browser instead.
            var unreachable = false
            if case .failed = s { unreachable = true }
            if case .waiting = s { unreachable = true }
            guard unreachable else { return }
            self.upstream = nil      // so its cancel doesn't close the session before the page is sent
            conn.cancel()
            self.respond(502, Self.page(title: "Couldn't reach the dev server",
                                        body: "Nothing answered on port \(port). It may still be starting; reload in a moment."))
        }
        conn.start(queue: queue)
        readUpstream(conn)
    }

    private func readUpstream(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            // A connection replaced after a port change must not close the browser's session.
            guard let self, conn === self.upstream else { return }
            if let data, !data.isEmpty { self.client.send(content: data, completion: .idempotent) }
            if done || error != nil { self.close() } else if !self.closed { self.readUpstream(conn) }
        }
    }

    private func sendUpstream<D: DataProtocol>(_ data: D) {
        upstream?.send(content: Data(data), completion: .idempotent)
    }

    private func respond(_ code: Int, _ html: String, headers: [(String, String)] = []) {
        let reason = [301: "Moved Permanently", 404: "Not Found", 431: "Request Header Fields Too Large",
                      502: "Bad Gateway", 503: "Service Unavailable"][code] ?? "Error"
        let body = Data(html.utf8)
        var head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        // Send, then end the stream (TLS close_notify), and only close once that has gone out.
        let client = self.client, queue = self.queue
        client.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
            client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                queue.asyncAfter(deadline: .now() + 0.5) { self?.close() }
            })
        })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        upstream?.cancel()
        client.cancel()
    }

    static func page(title: String, body: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><title>\(title)</title>
        <style>body{font:15px -apple-system,system-ui,sans-serif;margin:15vh auto;max-width:34em;padding:0 1.5em;color:#1d1d1f}
        h1{font-size:20px;margin:0 0 .5em}p{color:#6e6e73;line-height:1.5}@media(prefers-color-scheme:dark){body{background:#111;color:#f5f5f7}}</style>
        <h1>\(title)</h1><p>\(body)</p>
        """
    }
}

/// Tracks where a chunked request body ends, so the next request on the connection is found.
final class ChunkReader {
    private enum Phase { case size, data(Int), dataEnd, trailer }
    private var phase: Phase = .size
    private var line = Data()

    /// Returns how many bytes of `data` belong to this body and whether the body ended.
    func consume(_ data: Data) -> (used: Int, finished: Bool) {
        var i = data.startIndex
        while i < data.endIndex {
            switch phase {
            case .data(let n):
                let take = min(n, data.endIndex - i)
                i += take
                phase = n - take == 0 ? .dataEnd : .data(n - take)
            case .size, .dataEnd, .trailer:
                let b = data[i]; i += 1
                line.append(b)
                guard line.count >= 2, line.suffix(2) == Data([13, 10]) else { continue }
                let text = String(decoding: line.dropLast(2), as: UTF8.self)
                line.removeAll()
                switch phase {
                case .size:
                    let size = Int(text.split(separator: ";").first ?? "", radix: 16) ?? 0
                    phase = size == 0 ? .trailer : .data(size)
                case .dataEnd:
                    phase = .size
                case .trailer:
                    if text.isEmpty { phase = .size; return (i - data.startIndex, true) }
                default: break
                }
            }
        }
        return (i - data.startIndex, false)
    }
}
