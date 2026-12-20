import Foundation

struct DiscoveredConfig: Hashable {
    var dir: String
    var file: String
}

enum ProjectScanner {
    static let configNames = ["cloudflare.config.ts", "wrangler.jsonc", "wrangler.json", "wrangler.toml"]   // priority order
    static let skipped: Set<String> = ["node_modules", ".wrangler", ".cloudflare", ".git", "dist", ".output", ".next", ".localflare",
                                       ".worktrees", ".claude", ".cursor"]
    static let maxDepth = 8

    /// Recursively finds Cloudflare configs (cf or Wrangler) under `root`. Read-only.
    static func scan(root: String) -> [DiscoveredConfig] {
        let rootURL = URL(fileURLWithPath: root)
        var found: [DiscoveredConfig] = []
        let keys: [URLResourceKey] = [.isDirectoryKey]
        guard let walker = FileManager.default.enumerator(
            at: rootURL, includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]) else { return [] }

        var bestPerDir: [String: String] = [:]
        for case let url as URL in walker {
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                if skipped.contains(name) || walker.level > maxDepth || isLinkedWorktree(url.path) { walker.skipDescendants() }
                continue
            }
            guard let rank = configNames.firstIndex(of: name) else { continue }
            let dir = url.deletingLastPathComponent().path
            if let existing = bestPerDir[dir], let er = configNames.firstIndex(of: existing), er <= rank { continue }
            bestPerDir[dir] = name
        }
        for (dir, file) in bestPerDir { found.append(DiscoveredConfig(dir: dir, file: file)) }
        return found.sorted { $0.dir < $1.dir }
    }

    /// A `git worktree` copy of another checkout: its `.git` is a file pointing into `<repo>/.git/worktrees/`.
    /// Scanning it would list every Worker a second time. Submodules (also a `.git` file) are kept.
    static func isLinkedWorktree(_ dir: String) -> Bool {
        let gitPath = (dir as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDir), !isDir.boolValue,
              let text = try? String(contentsOfFile: gitPath, encoding: .utf8) else { return false }
        return text.hasPrefix("gitdir:") && text.contains("/worktrees/")
    }

    /// The git checkout a project folder belongs to (nearest folder with `.git`), or nil when it isn't in one.
    static func repoRoot(of dir: String, limit: Int = 8) -> String? {
        var cur = (dir as NSString).standardizingPath
        for _ in 0..<limit {
            if FileManager.default.fileExists(atPath: (cur as NSString).appendingPathComponent(".git")) { return cur }
            let parent = (cur as NSString).deletingLastPathComponent
            if parent == cur || parent.isEmpty || parent == "/" { break }
            cur = parent
        }
        return nil
    }

    /// Looks for a config directly inside a single project folder.
    static func config(inProjectFolder dir: String) -> DiscoveredConfig? {
        for name in configNames where FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(name)) {
            return DiscoveredConfig(dir: dir, file: name)
        }
        return nil
    }
}
