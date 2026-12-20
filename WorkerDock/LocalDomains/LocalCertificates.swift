import Foundation
import Security

/// A local certificate authority and one certificate for every project address.
/// Made with macOS's own `/usr/bin/openssl` and kept in the app's support folder. The CA is trusted once
/// during setup (the password prompt); after that, new certificates are issued without asking again.
enum LocalCertificates {
    static var folder: URL { Persistence.directory.appendingPathComponent("local-domains", isDirectory: true) }
    static var caCert: URL { folder.appendingPathComponent("ca.pem") }
    static var caKey: URL { folder.appendingPathComponent("ca.key") }
    static let caName = "WorkerDock Local CA"
    private static let p12Password = "workerdock"

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Creates the CA the first time. Returns its PEM path.
    @discardableResult
    static func ensureCA() throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: caCert.path), fm.fileExists(atPath: caKey.path) { return caCert }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "3650",
                     "-keyout", caKey.path, "-out", caCert.path,
                     "-subj", "/CN=\(caName)/O=WorkerDock",
                     "-addext", "basicConstraints=critical,CA:TRUE",
                     "-addext", "keyUsage=critical,keyCertSign,cRLSign"])
        chmod(caKey.path, 0o600)
        return caCert
    }

    /// Issues a certificate for exactly these host names and returns it as a TLS identity.
    static func identity(for hosts: [String]) throws -> SecIdentity {
        try ensureCA()
        let hosts = Array(Set(hosts)).sorted()
        guard !hosts.isEmpty else { throw Failure(message: "No addresses to issue a certificate for.") }
        let dir = folder.appendingPathComponent("leaf", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = dir.appendingPathComponent("leaf.key"), csr = dir.appendingPathComponent("leaf.csr")
        let cert = dir.appendingPathComponent("leaf.pem"), p12 = dir.appendingPathComponent("leaf.p12")
        let ext = dir.appendingPathComponent("leaf.ext")
        let san = hosts.map { "DNS:\($0)" }.joined(separator: ",")
        try """
        basicConstraints=CA:FALSE
        keyUsage=critical,digitalSignature,keyEncipherment
        extendedKeyUsage=serverAuth
        subjectAltName=\(san)
        """.write(to: ext, atomically: true, encoding: .utf8)

        try openssl(["req", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path, "-out", csr.path,
                     "-subj", "/CN=\(hosts[0])/O=WorkerDock"])
        // Browsers reject server certificates valid for more than about 13 months.
        try openssl(["x509", "-req", "-in", csr.path, "-CA", caCert.path, "-CAkey", caKey.path, "-CAcreateserial",
                     "-days", "397", "-sha256", "-extfile", ext.path, "-out", cert.path])
        try openssl(["pkcs12", "-export", "-inkey", key.path, "-in", cert.path, "-out", p12.path,
                     "-passout", "pass:\(p12Password)"])
        chmod(key.path, 0o600)
        return try loadIdentity(p12)
    }

    private static func loadIdentity(_ url: URL) throws -> SecIdentity {
        let data = try Data(contentsOf: url)
        var options: [String: Any] = [kSecImportExportPassphrase as String: p12Password]
        // Keep it out of the user's keychain where the OS allows it.
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let list = items as? [[String: Any]],
              let first = list.first, let id = first[kSecImportItemIdentity as String] else {
            throw Failure(message: "Couldn't load the local certificate (\(status)).")
        }
        return id as! SecIdentity
    }

    private static func openssl(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.currentDirectoryURL = folder
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw Failure(message: "openssl \(args.first ?? "") failed: \(text.prefix(200))")
        }
    }
}
