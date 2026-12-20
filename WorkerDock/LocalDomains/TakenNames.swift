import Foundation

/// Local addresses that something else on this Mac already uses, so WorkerDock never takes them over:
/// lines in /etc/hosts added by hand or by other apps, Herd and Valet sites (linked, parked, proxied,
/// secured) and Local sites. Maps a full host name (dash.test) to who uses it.
enum TakenNames {
    static func scan(tld: String, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     hostsFile: String = "/etc/hosts") -> [String: String] {
        var taken: [String: String] = [:]
        func add(_ host: String, _ owner: String) {
            let h = host.lowercased()
            guard h.hasSuffix("." + tld), taken[h] == nil else { return }
            taken[h] = owner
        }

        // /etc/hosts, except WorkerDock's own lines.
        if let text = try? String(contentsOfFile: hostsFile, encoding: .utf8) {
            for line in text.split(separator: "\n") where !line.hasSuffix("# WorkerDock") {
                let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                let parts = content.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 2 else { continue }
                let owner = line.contains("Local Site") ? "Local" : "/etc/hosts"
                for host in parts.dropFirst() { add(String(host), owner) }
            }
        }

        // Herd and Valet keep the same layout: a config.json with parked paths and a tld, a Sites folder of links,
        // and Nginx/Certificates files named after secured or proxied sites.
        let valetHomes = [("Herd", home.appendingPathComponent("Library/Application Support/Herd/config/valet")),
                          ("Valet", home.appendingPathComponent(".config/valet"))]
        let fm = FileManager.default
        for (app, dir) in valetHomes where fm.fileExists(atPath: dir.path) {
            var siteTLD = "test"
            var paths: [String] = [dir.appendingPathComponent("Sites").path]
            if let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                siteTLD = json["tld"] as? String ?? "test"
                paths += json["paths"] as? [String] ?? []
            }
            guard siteTLD == tld else { continue }
            for path in Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }) {
                for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] where !name.hasPrefix(".") {
                    add("\(name).\(tld)", app)
                }
            }
            for sub in ["Nginx", "Certificates"] {
                for file in (try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent(sub).path)) ?? [] {
                    // dash.test.conf, dash.test.crt
                    let host = file.split(separator: ".").dropLast().joined(separator: ".")
                    add(host, app)
                }
            }
        }

        // Local (Flywheel) sites, including ones that are stopped.
        let localSites = home.appendingPathComponent("Library/Application Support/Local/sites.json")
        if let data = try? Data(contentsOf: localSites),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            for site in json.values { if let domain = site["domain"] as? String { add(domain, "Local") } }
        }
        return taken
    }
}
