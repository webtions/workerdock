import Foundation
import AppKit

/// Clean local addresses (https://dash.test) for projects: names, the proxy's route table, the certificate.
@MainActor
extension AppModel {
    /// Lowercase letters, digits and dashes, from the project's own name.
    static func slug(_ s: String) -> String {
        let lowered = s.lowercased()
        var out = ""
        for ch in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(ch) && ch.isASCII { out.unicodeScalars.append(ch) }
            else if !out.hasSuffix("-") { out += "-" }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "app" : String(trimmed.prefix(63))
    }

    /// Every visible project's address name, unique: a second "api" becomes "api-2".
    func addressNames() -> [String: String] {
        var names: [String: String] = [:]
        let suffix = "." + localTLD
        // Names Herd, Valet, Local or /etc/hosts already use are never taken over.
        var used = Set(takenHosts.keys.compactMap { $0.hasSuffix(suffix) ? String($0.dropLast(suffix.count)) : nil })
        // Projects with a name set by hand keep it; the rest are numbered around them.
        let ordered = visibleProjects.sorted { ($0.address != nil ? 0 : 1, $0.path) < ($1.address != nil ? 0 : 1, $1.path) }
        for p in ordered {
            let base = Self.slug(p.address ?? displayName(p))
            var name = base, n = 2
            while used.contains(name) { name = "\(base)-\(n)"; n += 1 }
            used.insert(name)
            names[p.id] = name
        }
        return names
    }

    var localTLD: String { settings.localTLD == "localhost" ? "localhost" : "test" }

    /// True when addresses work: the CA is trusted and, for .test, lookups reach WorkerDock.
    var localDomainsReady: Bool {
        settings.localDomains && localStatus.ready && localProxy.isRunning
    }

    /// https://dash.test, or with WorkerDock's own port when another app holds 443.
    func localURL(_ id: String) -> URL? {
        guard localDomainsReady, let name = addressNames()[id] else { return nil }
        return URL(string: "https://\(name).\(localTLD)")
    }

    /// The address to open: the clean one when set up, else the dev server's own.
    func browserURL(_ id: String) -> URL? {
        guard let url = runtime(id).url else { return nil }
        guard let clean = localURL(id) else { return url }
        // Keep any path the dev server printed (e.g. a base path).
        let path = url.path == "/" ? "" : url.path
        return URL(string: clean.absoluteString + path) ?? clean
    }

    enum AddressResult: Equatable {
        case saved(String)
        case taken(host: String, by: String, fix: String)
    }

    /// The project's preferred name: set by hand, or from its own name.
    func preferredAddress(_ p: Project) -> String { Self.slug(p.address ?? displayName(p)) }

    /// Why a project isn't at its preferred address, e.g. "trigv-html.test is used by Herd".
    func addressNote(_ id: String) -> String? {
        guard let p = project(id), let actual = addressNames()[id] else { return nil }
        let wanted = preferredAddress(p)
        guard wanted != actual else { return nil }
        let host = "\(wanted).\(localTLD)"
        if let owner = takenHosts[host] {
            return "\(host) is used by \(owner.app), so this project uses \(actual).\(localTLD). \(owner.fix)"
        }
        let other = visibleProjects.first { $0.id != id && addressNames()[$0.id] == wanted }.map(displayName) ?? "another project"
        return "\(host) is used by \(other) in \(AppInfo.name), so this project uses \(actual).\(localTLD)."
    }

    /// Saves a name typed by the user, unless another app, the hosts file or another project uses it.
    /// An empty name goes back to the automatic one.
    func setAddress(_ id: String, _ typed: String) -> AddressResult {
        takenHosts = TakenNames.scan(tld: localTLD)
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        let name = trimmed.isEmpty ? nil : Self.slug(trimmed)
        if let name {
            let host = "\(name).\(localTLD)"
            if let owner = takenHosts[host] { return .taken(host: host, by: owner.app, fix: owner.fix) }
            let names = addressNames()
            if let other = visibleProjects.first(where: { $0.id != id && names[$0.id] == name }) {
                return .taken(host: host, by: "\(displayName(other)) in \(AppInfo.name)", fix: "Pick another name.")
            }
        }
        setProjectAddress(id, name)
        refreshLocalDomains()
        return .saved("https://\(addressNames()[id] ?? name ?? "").\(localTLD)")
    }

    /// Starts or stops the proxy and DNS to match the settings, and re-issues the certificate when names change.
    func refreshLocalDomains() {
        guard !isDemo else { return }
        localStatus = LocalDomainSetup.status()
        takenHosts = TakenNames.scan(tld: localTLD)
        guard settings.localDomains, localStatus.ready else {
            localProxy.stop(); issuedHosts = []
            if localStatus.installed { LocalDomainSetup.writeHostsList([]) }
            return
        }
        let tld = localTLD
        let names = addressNames()
        let hosts = names.values.map { "\($0).\(tld)" }.sorted()
        LocalDomainSetup.writeHostsList(hosts)
        syncLocalRoutes(names: names)
        guard hosts != issuedHosts || !localProxy.isRunning else { return }
        issuedHosts = hosts
        Task.detached(priority: .utility) { [weak self] in
            do {
                let identity = try LocalCertificates.identity(for: hosts)
                await MainActor.run {
                    guard let self else { return }
                    do { try self.localProxy.start(identity: identity); self.localError = nil }
                    catch { self.localError = "Couldn't start the local proxy: \(error.localizedDescription)" }
                }
            } catch {
                await MainActor.run { self?.localError = error.localizedDescription; self?.issuedHosts = [] }
            }
        }
    }

    /// Picks up names freed or taken in Herd, Valet, Local or /etc/hosts since the last look.
    func recheckTakenNames() {
        guard settings.localDomains, localStatus.ready else { return }
        let fresh = TakenNames.scan(tld: localTLD)
        if fresh != takenHosts { refreshLocalDomains() }
    }

    /// Points each address at its project's current port. Cheap; called whenever runtimes change.
    func syncLocalRoutes(names: [String: String]? = nil) {
        guard settings.localDomains else { return }
        let names = names ?? addressNames()
        var routes: [String: LocalRoute] = [:]
        for p in visibleProjects {
            guard let name = names[p.id] else { continue }
            let rt = runtime(p.id)
            let port = rt.status == .running ? (rt.url?.port ?? p.port) : nil
            routes[name] = LocalRoute(port: port, title: displayName(p))
        }
        localProxy.update(routes: routes, tld: localTLD)
    }

    /// Runs the one-time setup (password prompt) and turns addresses on.
    func setUpLocalDomains() {
        localBusy = true
        localError = nil
        // The trust step shows macOS's own dialog, which needs the main thread and an active app.
        do {
            try LocalCertificates.ensureCA()
            NSApp.activate(ignoringOtherApps: true)
            if !LocalDomainSetup.caIsTrusted() { try LocalDomainSetup.trustCA() }
        } catch is LocalDomainSetup.Cancelled {
            localBusy = false; return
        } catch {
            localBusy = false; localError = error.localizedDescription; return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            var message: String?
            do { if !LocalDomainSetup.status().installed { try LocalDomainSetup.install() } }
            catch is LocalDomainSetup.Cancelled { message = nil }
            catch { message = error.localizedDescription }
            await MainActor.run {
                guard let self else { return }
                self.localBusy = false
                self.localError = message
                self.settings.localDomains = LocalDomainSetup.status().ready
                self.issuedHosts = []
                self.refreshLocalDomains()
            }
        }
    }

    /// Removes the setup (password prompt) and turns addresses off.
    func removeLocalDomains() {
        localBusy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            var message: String?
            do { try LocalDomainSetup.uninstall() }
            catch is LocalDomainSetup.Cancelled { message = nil }
            catch { message = error.localizedDescription }
            await MainActor.run {
                guard let self else { return }
                self.localBusy = false
                self.localError = message
                if message == nil { self.settings.localDomains = false }
                self.refreshLocalDomains()
            }
        }
    }
}
