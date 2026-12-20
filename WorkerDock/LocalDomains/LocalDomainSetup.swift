import Foundation
import AppKit
import Security

/// The parts of clean addresses that need an administrator, installed once:
/// - WorkerDock's local certificate authority, trusted through macOS's own dialog;
/// - launchd services that listen on `[::1]:443` and `[::1]:80` and pass connections to WorkerDock's proxy;
/// - a helper that keeps a WorkerDock block in `/etc/hosts` (`::1 name.test`) in step with the project list.
///
/// Everything uses the IPv6 loopback `::1`. Herd, Valet and Local listen on `127.0.0.1`, so WorkerDock never
/// takes their ports, and `/etc/hosts` entries win over their `.test` resolvers (the way Local adds its sites).
enum LocalDomainSetup {
    static let httpsLabel = "dev.workerdock.https"
    static let httpLabel = "dev.workerdock.http"
    static let hostsLabel = "dev.workerdock.hosts"
    static let hostsHelper = "/Library/PrivilegedHelperTools/dev.workerdock.hosts-sync"
    static func daemonPath(_ label: String) -> String { "/Library/LaunchDaemons/\(label).plist" }
    /// Names WorkerDock wants in /etc/hosts, one per line. The helper watches this file.
    static var hostsList: URL { LocalCertificates.folder.appendingPathComponent("hosts.txt") }

    struct Status: Equatable {
        var caTrusted = false
        var installed = false
        /// An app other than WorkerDock listening on [::1]:443.
        var port443Owner: String?

        var ready: Bool { caTrusted && installed }
    }

    static func status() -> Status {
        var s = Status()
        s.caTrusted = caIsTrusted()
        let fm = FileManager.default
        s.installed = fm.fileExists(atPath: daemonPath(httpsLabel)) && fm.fileExists(atPath: daemonPath(hostsLabel))
        if !s.installed, ipv6PortInUse(443) { s.port443Owner = owner(ofPort: 443) ?? "another app" }
        return s
    }

    /// True when something accepts connections on [::1]:port.
    static func ipv6PortInUse(_ port: Int) -> Bool {
        let s = socket(AF_INET6, SOCK_STREAM, 0)
        defer { Darwin.close(s) }
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(UInt16(port).bigEndian)
        addr.sin6_addr = in6addr_loopback
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        return ok == 0
    }

    static func owner(ofPort port: Int) -> String? {
        let out = run("/usr/sbin/lsof", ["-nP", "-iTCP@[::1]:\(port)", "-sTCP:LISTEN", "-Fc"])
        return out.split(separator: "\n").first(where: { $0.hasPrefix("c") }).map { String($0.dropFirst()) }
    }

    static func caIsTrusted() -> Bool {
        guard FileManager.default.fileExists(atPath: LocalCertificates.caCert.path),
              let cert = try? caCertificate() else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// Writes the names for /etc/hosts. The helper picks the change up on its own; no prompt.
    static func writeHostsList(_ names: [String]) {
        let text = names.sorted().joined(separator: "\n") + "\n"
        if (try? String(contentsOf: hostsList, encoding: .utf8)) == text { return }
        try? FileManager.default.createDirectory(at: LocalCertificates.folder, withIntermediateDirectories: true)
        try? text.write(to: hostsList, atomically: true, encoding: .utf8)
    }

    /// Installs the services and the hosts helper with one password prompt.
    static func install() throws {
        let folder = LocalCertificates.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: hostsList.path) { try "".write(to: hostsList, atomically: true, encoding: .utf8) }
        try writePlist(portDaemon(label: httpsLabel, listen: 443, forwardTo: Int(LocalProxy.httpsPort)), label: httpsLabel, to: folder)
        try writePlist(portDaemon(label: httpLabel, listen: 80, forwardTo: Int(LocalProxy.httpPort)), label: httpLabel, to: folder)
        try writePlist(hostsDaemon(), label: hostsLabel, to: folder)
        let script = folder.appendingPathComponent("hosts-sync.sh")
        try hostsSyncScript.write(to: script, atomically: true, encoding: .utf8)

        var lines = ["set -e",
                     "mkdir -p /Library/PrivilegedHelperTools",
                     "cp \(q(script.path)) \(hostsHelper)",
                     "chown root:wheel \(hostsHelper)",
                     "chmod 755 \(hostsHelper)"]
        for label in [httpsLabel, httpLabel, hostsLabel] {
            let src = folder.appendingPathComponent("\(label).plist").path
            lines += ["launchctl bootout system/\(label) 2>/dev/null || true",
                      "cp \(q(src)) \(daemonPath(label))",
                      "chown root:wheel \(daemonPath(label))",
                      "chmod 644 \(daemonPath(label))",
                      "launchctl bootstrap system \(daemonPath(label))"]
        }
        try runAsAdmin(lines.joined(separator: "; "))
    }

    /// Removes everything `install` added, with one password prompt.
    static func uninstall() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: daemonPath(hostsLabel)) || fm.fileExists(atPath: daemonPath(httpsLabel)) else { return }
        var lines: [String] = []
        for label in [httpsLabel, httpLabel, hostsLabel] {
            lines += ["launchctl bootout system/\(label) 2>/dev/null || true", "rm -f \(daemonPath(label))"]
        }
        // Run the helper with no names so it removes the WorkerDock block from /etc/hosts.
        lines += ["if [ -x \(hostsHelper) ]; then \(hostsHelper) /nonexistent; fi", "rm -f \(hostsHelper)"]
        try runAsAdmin(lines.joined(separator: "; "))
    }

    /// Rewrites only lines that end in "# WorkerDock". Names are checked strictly and always point at ::1,
    /// so the list file can't add anything else to /etc/hosts.
    static let hostsSyncScript = """
    #!/bin/sh
    LIST="$1"
    HOSTS=/etc/hosts
    TMP=$(/usr/bin/mktemp /tmp/workerdock-hosts.XXXXXX) || exit 1
    /usr/bin/grep -v ' # WorkerDock$' "$HOSTS" > "$TMP"
    if [ -f "$LIST" ]; then
      /usr/bin/grep -E '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.(test|localhost)$' "$LIST" | /usr/bin/head -n 2000 | while read -r name; do
        printf '::1 %s # WorkerDock\\n' "$name" >> "$TMP"
      done
    fi
    if ! /usr/bin/cmp -s "$TMP" "$HOSTS"; then
      /bin/cat "$TMP" > "$HOSTS"
      /usr/bin/dscacheutil -flushcache
      /usr/bin/killall -HUP mDNSResponder 2>/dev/null
    fi
    /bin/rm -f "$TMP"
    exit 0

    """

    private static func portDaemon(label: String, listen: Int, forwardTo: Int) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": ["/usr/bin/nc", "127.0.0.1", String(forwardTo)],
            "UserName": "nobody",
            "inetdCompatibility": ["Wait": false],
            "Sockets": ["Listeners": ["SockNodeName": "::1", "SockServiceName": String(listen), "SockFamily": "IPv6"]],
        ]
    }

    private static func hostsDaemon() -> [String: Any] {
        [
            "Label": hostsLabel,
            "ProgramArguments": [hostsHelper, hostsList.path],
            "WatchPaths": [hostsList.path],
            "RunAtLoad": true,
        ]
    }

    private static func writePlist(_ plist: [String: Any], label: String, to folder: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: folder.appendingPathComponent("\(label).plist"))
    }

    // MARK: Certificate trust

    /// Adds the CA to the login keychain and trusts it for websites. macOS shows its own password dialog;
    /// a root script can't do this ("authorization was denied since no user interaction was possible").
    static func trustCA() throws {
        let cert = try caCertificate()
        let add = SecItemAdd([kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert] as CFDictionary, nil)
        guard add == errSecSuccess || add == errSecDuplicateItem else { throw failure(add) }
        let settings: [[String: Any]] = [[kSecTrustSettingsResult as String: SecTrustSettingsResult.trustRoot.rawValue]]
        let status = SecTrustSettingsSetTrustSettings(cert, .user, settings as CFArray)
        guard status == errSecSuccess else { throw failure(status) }
    }

    /// Removes the trust and the certificate from the login keychain. Call on the main thread: macOS asks first.
    static func untrustCA() throws {
        guard let cert = try? caCertificate() else { return }
        let status = SecTrustSettingsRemoveTrustSettings(cert, .user)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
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

    // MARK: Helpers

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

    private static func run(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
