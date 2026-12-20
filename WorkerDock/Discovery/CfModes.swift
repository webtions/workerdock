import Foundation

/// One Worker that a `cloudflare.config.ts` returns for a mode (`cf dev --mode <name>`).
/// Some projects keep several Workers in one config and pick one with `--mode`.
struct ModeWorker: Hashable {
    /// nil is the default (no `--mode`).
    var mode: String?
    var name: String
    var mainEntry: String?
    var compatibilityDate: String?
    var bindings: [WorkerBinding]
    /// Names only. Values never leave the helper script.
    var varNames: [String]
}

/// Asks the project's own `@cloudflare/config` package which Worker each mode returns.
/// A config is code, so its modes can't be listed by reading it; the mode names are taken from the
/// file (`mode === "cron"`, `case "cron":`) and each one is checked by loading the config with it.
enum CfModes {
    /// Quoted names compared with the mode in the config. Empty when the config doesn't look at `mode`.
    static func candidates(in text: String) -> [String] {
        guard text.range(of: #"\bmode\b"#, options: .regularExpression) != nil else { return [] }
        let patterns = [#"mode\s*[!=]==?\s*["'`]([\w.-]+)["'`]"#, #"["'`]([\w.-]+)["'`]\s*[!=]==?\s*(?:ctx\.)?mode\b"#,
                        #"\bcase\s+["'`]([\w.-]+)["'`]\s*:"#]
        var found: [String] = []
        for p in patterns {
            let re = try! NSRegularExpression(pattern: p)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: 1), in: text), !found.contains(String(text[r])) { found.append(String(text[r])) }
            }
        }
        return found
    }

    /// The Workers the default mode and each candidate mode return, in that order. Modes that fail to load
    /// are left out. Returns [] when the project has no `@cloudflare/config` or node isn't found.
    static func load(dir: String, configFile: String, modes: [String], env: [String: String]) -> [ModeWorker] {
        guard let helper = helperURL() else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["node", helper.path, (dir as NSString).appendingPathComponent(configFile), "-"] + modes
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        return parse(data)
    }

    /// Modes are separate Workers only when they run different code (different entry files), like a site,
    /// a cron runner and a tracker. Modes that rename or reconfigure the same code (preview, staging,
    /// production) are environments of one project, even when the deployed name differs.
    static func areSeparateWorkers(_ workers: [ModeWorker]) -> Bool {
        Set(workers.map(\.name)).count > 1 && Set(workers.map { $0.mainEntry ?? "" }).count > 1
    }

    static func parse(_ data: Data) -> [ModeWorker] {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { o in
            guard let name = o["name"] as? String, !name.isEmpty else { return nil }
            let mode = o["mode"] as? String
            let bindings = ((o["bindings"] as? [[String: Any]]) ?? []).compactMap { b -> WorkerBinding? in
                guard let n = b["name"] as? String, let t = b["type"] as? String else { return nil }
                return WorkerBinding(kind: kind(forType: t), name: n, detail: b["detail"] as? String)
            }
            return ModeWorker(mode: mode == "-" ? nil : mode, name: name,
                              mainEntry: o["main"] as? String, compatibilityDate: o["compatibilityDate"] as? String,
                              bindings: bindings, varNames: (o["vars"] as? [String]) ?? [])
        }
    }

    static func kind(forType t: String) -> BindingKind {
        switch t {
        case "d1": return .d1
        case "kv": return .kv
        case "r2": return .r2
        case "queue": return .queue
        case "durable-object", "durableObject": return .durableObject
        case "workflow": return .workflow
        case "worker", "service": return .service
        case "ai": return .ai
        case "vectorize": return .vectorize
        case "hyperdrive": return .hyperdrive
        case "analytics-engine", "analyticsEngine": return .analytics
        case "browser": return .browser
        case "assets": return .assets
        default: return .other
        }
    }

    /// Written to the app's support folder on first use, so it can run with the project's own node.
    private static func helperURL() -> URL? {
        let url = Persistence.directory.appendingPathComponent("cf-modes.mjs")
        if (try? String(contentsOf: url, encoding: .utf8)) != helperSource {
            try? FileManager.default.createDirectory(at: Persistence.directory, withIntermediateDirectories: true)
            guard (try? helperSource.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        }
        return url
    }

    /// Loads the config once per mode with the project's own `@cloudflare/config` and prints names and
    /// binding types only. Text, JSON and secret values are never printed.
    static let helperSource = #"""
    import { existsSync } from "node:fs";
    import { dirname, join } from "node:path";
    import { pathToFileURL } from "node:url";
    const [configPath, ...modes] = process.argv.slice(2);
    function find() {
      for (let d = dirname(configPath); ; d = dirname(d)) {
        for (const rel of ["node_modules/@cloudflare/config/dist/index.mjs", "node_modules/cf/node_modules/@cloudflare/config/dist/index.mjs"]) {
          if (existsSync(join(d, rel))) return join(d, rel);
        }
        if (d === dirname(d)) return null;
      }
    }
    const libPath = find();
    if (!libPath) { console.log("[]"); process.exit(0); }
    const lib = await import(pathToFileURL(libPath).href);
    const out = [];
    for (const m of modes) {
      try {
        const r = await lib.loadAndParseConfig(configPath, { mode: m === "-" ? undefined : m });
        const w = r.config?.worker;
        if (!w?.name) continue;
        const bindings = [], vars = [];
        for (const [name, b] of Object.entries(w.env ?? {})) {
          const type = b?.type ?? "other";
          if (type === "text" || type === "json") vars.push(name);
          else if (type !== "secret" && type !== "secrets-store-secret") bindings.push({ name, type, detail: typeof b?.name === "string" ? b.name : undefined });
        }
        const main = typeof w.entrypoint === "string" ? w.entrypoint : typeof w.main === "string" ? w.main : undefined;
        out.push({ mode: m, name: w.name, main, compatibilityDate: w.compatibilityDate, bindings, vars });
      } catch {}
    }
    console.log(JSON.stringify(out));
    """#
}
