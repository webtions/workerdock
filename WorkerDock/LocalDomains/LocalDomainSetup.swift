import Foundation
import AppKit
import Security

/// The parts of clean addresses that need an administrator: trusting the local CA, sending `.test`
/// lookups to WorkerDock, and having macOS hand ports 443 and 80 to WorkerDock's proxy.
/// All of it is done in one password prompt and undone in one.
enum LocalDomainSetup {
    static let httpsLabel = "dev.workerdock.https"
    static let httpLabel = "dev.workerdock.http"
    static let resolverPath = "/etc/resolver/test"
    static func daemonPath(_ label: String) -> String { "/Library/LaunchDaemons/\(label).plist" }

    struct Status: Equatable {
        var caTrusted = false
        var portsInstalled = false
        var resolverOurs = false
        /// Another app's resolver for .test (for example Herd's dnsmasq).
        var resolverTaken = false
        /// Any .test name already reaches this Mac (WorkerDock's resolver, or Herd/Valet's dnsmasq).
        var testResolvesLocally = false
        /// The app holding port 443 when it isn't WorkerDock.
        var port443Owner: String?

        func ready(tld: String) -> Bool { caTrusted && (tld == "localhost" || testResolvesLocally) }
    }

    static func status() -> Status {
        var s = Status()
        s.caTrusted = caIsTrusted()
        s.portsInstalled = FileManager.default.fileExists(atPath: daemonPath(httpsLabel))
        if let text = try? String(contentsOfFile: resolverPath, encoding: .utf8) {
            s.resolverOurs = text.contains("port \(LocalDNS.port)")
            s.resolverTaken = !s.resolverOurs
        }
        if !s.portsInstalled { s.port443Owner = owner(ofPort: 443) }
        s.testResolvesLocally = resolvesToLoopback("workerdock-check.test")
        return s
    }

    /// The name of the process listening on a local port, or nil when the port is free.
    static func owner(ofPort port: Int) -> String? {
        let out = run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fc"])
        if let name = out.split(separator: "\n").first(where: { $0.hasPrefix("c") }) { return String(name.dropFirst()) }
        // lsof can't see processes of other users (root); a connection tells us something is there.
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(s) }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                               sin_port: in_port_t(UInt16(port).bigEndian), sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                               sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return ok == 0 ? "another app" : nil
    }

    static func resolvesToLoopback(_ host: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(res) }
        let ip = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        return UInt32(bigEndian: ip) >> 24 == 127
    }

    static func caIsTrusted() -> Bool {
        guard FileManager.default.fileExists(atPath: LocalCertificates.caCert.path),
              let cert = try? caCertificate() else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// Installs everything with one password prompt. Ports 443/80 are skipped when another app holds them.
    static func install(tld: String) throws {
        try LocalCertificates.ensureCA()
        let s = status()
        let folder = LocalCertificates.folder
        try writeDaemon(label: httpsLabel, listen: 443, forwardTo: Int(LocalProxy.httpsPort), to: folder)
        try writeDaemon(label: httpLabel, listen: 80, forwardTo: Int(LocalProxy.httpPort), to: folder)

        // macOS only accepts certificate trust approved on screen, so this is its own system dialog;
        // a root script gets "authorization was denied since no user interaction was possible".
        var lines = ["set -e"]
        if tld == "test" && !s.resolverTaken {
            lines += ["mkdir -p /etc/resolver",
                      "printf 'nameserver 127.0.0.1\\nport \(LocalDNS.port)\\n' > \(resolverPath)"]
        }
        if s.port443Owner == nil {
            for label in [httpsLabel, httpLabel] {
                let src = folder.appendingPathComponent("\(label).plist").path
                lines += ["launchctl bootout system/\(label) 2>/dev/null || true",
                          "cp \(q(src)) \(daemonPath(label))",
                          "chown root:wheel \(daemonPath(label))",
                          "chmod 644 \(daemonPath(label))",
                          "launchctl bootstrap system \(daemonPath(label))"]
            }
        }
        if lines.count > 1 { try runAsAdmin(lines.joined(separator: "; ")) }
    }

    /// Adds the CA to the login keychain and trusts it for websites. macOS shows its own password dialog.
    static func trustCA() throws {
        let cert = try caCertificate()
        let add = SecItemAdd([kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert] as CFDictionary, nil)
        guard add == errSecSuccess || add == errSecDuplicateItem else { throw failure(add) }
        let settings: [[String: Any]] = [[kSecTrustSettingsResult as String: SecTrustSettingsResult.trustRoot.rawValue]]
        let status = SecTrustSettingsSetTrustSettings(cert, .user, settings as CFArray)
        guard status == errSecSuccess else { throw failure(status) }
    }

    static func untrustCA() {
        guard let cert = try? caCertificate() else { return }
        SecTrustSettingsRemoveTrustSettings(cert, .user)
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert] as CFDictionary)
    }

    private static func caCertificate() throws -> SecCertificate {
        let pem = try String(contentsOf: LocalCertificates.caCert, encoding: .utf8)
        let base64 = pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: base64), let cert = SecCertificateCreateWithData(nil, der as CFData) else {
            throw LocalCertificates.Failure(message: "The local certificate is damaged. Remove Setup and set it up again.")
        }
        return cert
    }

    private static func failure(_ status: OSStatus) -> Error {
        if status == errSecAuthFailed || status == errAuthorizationCanceled || status == errSecUserCanceled { return Cancelled() }
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return LocalCertificates.Failure(message: "macOS didn't trust the local certificate: \(text)")
    }

    /// Removes everything `install` added, with one password prompt.
    static func uninstall() throws {
        var lines: [String] = []
        for label in [httpsLabel, httpLabel] {
            lines += ["launchctl bootout system/\(label) 2>/dev/null || true", "rm -f \(daemonPath(label))"]
        }
        lines += ["grep -q 'port \(LocalDNS.port)' \(resolverPath) 2>/dev/null && rm -f \(resolverPath) || true"]
        untrustCA()
        let needsAdmin = FileManager.default.fileExists(atPath: daemonPath(httpsLabel))
            || (try? String(contentsOfFile: resolverPath, encoding: .utf8))?.contains("port \(LocalDNS.port)") == true
        guard needsAdmin else { return }
        try runAsAdmin(lines.joined(separator: "; "))
    }

    /// A launchd service that listens on a privileged port (IPv4 and IPv6 loopback) and hands each
    /// connection to `nc`, which passes it to the proxy. nc runs as `nobody`; nothing of WorkerDock runs as root.
    private static func writeDaemon(label: String, listen: Int, forwardTo: Int, to folder: URL) throws {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/nc", "127.0.0.1", String(forwardTo)],
            "UserName": "nobody",
            "inetdCompatibility": ["Wait": false],
            "Sockets": ["Listeners": [
                ["SockNodeName": "127.0.0.1", "SockServiceName": String(listen)],
                ["SockNodeName": "::1", "SockServiceName": String(listen)],
            ]],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("\(label).plist"))
    }

    struct Cancelled: Error, LocalizedError { var errorDescription: String? { "Setup was cancelled." } }

    private static func runAsAdmin(_ shell: String) throws {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges with prompt \"\(AppInfo.name) needs your password to set up local addresses.\""
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw Cancelled() }
            throw LocalCertificates.Failure(message: (error[NSAppleScript.errorMessage] as? String) ?? "Setup failed.")
        }
    }

    private static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    @discardableResult
    private static func run(_ tool: String, _ args: [String], status: Bool = false) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return status ? String(p.terminationStatus) : String(decoding: data, as: UTF8.self)
    }
}
