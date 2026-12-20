import Foundation
import Network

/// Answers DNS questions for `*.test` with 127.0.0.1, on loopback only. macOS sends `.test` lookups here
/// because setup writes `/etc/resolver/test` pointing at this port.
final class LocalDNS: @unchecked Sendable {
    static let port: UInt16 = 47053
    private let queue = DispatchQueue(label: "dev.workerdock.dns")
    private var listener: NWListener?
    private let suffix: String

    init(tld: String = "test") { suffix = "." + tld }

    func start() throws {
        stop()
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: self.queue)
            self.receive(conn)
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() { listener?.cancel(); listener = nil }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, let reply = Self.answer(data, suffix: self.suffix) { conn.send(content: reply, completion: .idempotent) }
            if error == nil { self.receive(conn) } else { conn.cancel() }
        }
    }

    /// Builds the reply to one query: an A record of 127.0.0.1 for names ending in the TLD, and an empty
    /// answer otherwise (including AAAA, so browsers use the IPv4 address the port handoff listens on).
    static func answer(_ q: Data, suffix: String) -> Data? {
        let b = [UInt8](q)
        guard b.count >= 12, b[4] == 0, b[5] == 1 else { return nil }   // exactly one question
        var i = 12
        var labels: [String] = []
        while i < b.count, b[i] != 0 {
            let len = Int(b[i]); i += 1
            guard len < 64, i + len <= b.count else { return nil }
            labels.append(String(decoding: b[i..<i + len], as: UTF8.self)); i += len
        }
        i += 1
        guard i + 4 <= b.count else { return nil }
        let qtype = Int(b[i]) << 8 | Int(b[i + 1])
        let questionEnd = i + 4
        let name = labels.joined(separator: ".").lowercased()
        let matches = ("." + name).hasSuffix(suffix)
        let giveA = matches && qtype == 1

        var r = [UInt8]()
        r += b[0..<2]                                   // same id
        r += [0x81, matches ? 0x80 : 0x83]              // response, recursion available; NXDOMAIN when not ours
        r += [0x00, 0x01, 0x00, giveA ? 0x01 : 0x00, 0x00, 0x00, 0x00, 0x00]
        r += b[12..<questionEnd]                        // the question, echoed
        if giveA {
            r += [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01]   // pointer to the name, type A, class IN
            r += [0x00, 0x00, 0x00, 0x3C, 0x00, 0x04]   // TTL 60, 4 bytes
            r += [127, 0, 0, 1]
        }
        return Data(r)
    }
}
