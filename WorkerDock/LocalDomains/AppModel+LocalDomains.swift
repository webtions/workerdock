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
        var used = Set<String>()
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
        settings.localDomains && localStatus.ready(tld: localTLD) && localProxy.isRunning
    }

    /// https://dash.test, or with WorkerDock's own port when another app holds 443.
    func localURL(_ id: String) -> URL? {
        guard localDomainsReady, let name = addressNames()[id] else { return nil }
        let port = localStatus.portsInstalled ? "" : ":\(LocalProxy.httpsPort)"
        return URL(string: "https://\(name).\(localTLD)\(port)")
    }

    /// The address to open: the clean one when set up, else the dev server's own.
    func browserURL(_ id: String) -> URL? {
        guard let url = runtime(id).url else { return nil }
        guard let clean = localURL(id) else { return url }
        // Keep any path the dev server printed (e.g. a base path).
        let path = url.path == "/" ? "" : url.path
        return URL(string: clean.absoluteString + path) ?? clean
    }

    func setAddress(_ id: String, _ name: String?) {
        let typed = name?.trimmingCharacters(in: .whitespaces) ?? ""
        setProjectAddress(id, typed.isEmpty ? nil : Self.slug(typed))
        refreshLocalDomains()
    }

    /// Starts or stops the proxy and DNS to match the settings, and re-issues the certificate when names change.
    func refreshLocalDomains() {
        guard !isDemo else { return }
        localStatus = LocalDomainSetup.status()
        guard settings.localDomains, localStatus.caTrusted else {
            localProxy.stop(); localDNS.stop(); issuedHosts = []
            return
        }
        let tld = localTLD
        let names = addressNames()
        let hosts = names.values.map { "\($0).\(tld)" }.sorted()
        if tld == "test" { try? localDNS.start() } else { localDNS.stop() }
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
        let tld = localTLD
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
            do { try LocalDomainSetup.install(tld: tld) }
            catch is LocalDomainSetup.Cancelled { message = nil }
            catch { message = error.localizedDescription }
            await MainActor.run {
                guard let self else { return }
                self.localBusy = false
                self.localError = message
                self.settings.localDomains = LocalDomainSetup.caIsTrusted()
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
