import SwiftUI
import AppKit

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let projects = model.visibleProjects
        if projects.isEmpty {
            Text("No projects yet")
        } else {
            // Favorites, then projects with something running, then the rest. Workers of one repo share a submenu.
            let all = model.groupedEntries(projects)
            let favorites = all.filter(model.isFavorite)
            let entries = all.filter { !model.isFavorite($0) }
            let active = entries.filter(isActive)
            let idle = entries.filter { !isActive($0) }
            ForEach(favorites) { EntryMenu(entry: $0) }
            if !favorites.isEmpty && !entries.isEmpty { Divider() }
            ForEach(active) { EntryMenu(entry: $0) }
            if !active.isEmpty && !idle.isEmpty { Divider() }
            ForEach(idle) { EntryMenu(entry: $0) }
        }

        Divider()
        Button("Show Main Window") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Stop All") {
            Task {
                for p in model.projects where model.runtime(p.id).status.isActive { await model.stopAsync(p.id) }
            }
        }
        .disabled(model.runningCount == 0)
        Button("Rescan Folders") { model.rescan() }
        Divider()
        Button("Quit \(AppInfo.name)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

extension MenuBarContent {
    private func isActive(_ e: ProjectEntry) -> Bool {
        switch e {
        case .single(let p): return model.runtime(p.id).status.isActive
        case .group(let g): return model.runningCount(in: g) > 0
        }
    }
}

/// A single project, or a repo submenu listing its Workers.
struct EntryMenu: View {
    @Environment(AppModel.self) private var model
    let entry: ProjectEntry

    var body: some View {
        switch entry {
        case .single(let p):
            ProjectMenu(project: p)
        case .group(let g):
            let running = model.runningCount(in: g)
            let dot = running > 0 ? "●" : "○"
            Menu("\(dot)  \(g.name)  (\(running > 0 ? "\(running) of \(g.projects.count) running" : "\(g.projects.count) Workers"))") {
                ForEach(g.projects) { ProjectMenu(project: $0) }
            }
        }
    }
}

struct ProjectMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let project: Project

    var body: some View {
        let rt = model.runtime(project.id)
        let port = rt.port ?? (rt.status.isActive ? project.port : nil)
        let title = "\(rt.status == .running ? "●" : rt.status == .starting ? "◐" : "○")  \(model.displayName(project))" + (port.map { "  :\($0)" } ?? "")

        Menu(title) {
            if rt.status.isActive {
                Button("Stop") { model.stop(project.id) }
                Button("Restart") { model.restart(project.id) }
            } else {
                Button("Start") { model.start(project.id) }
            }
            Divider()
            Button("Open in Browser") { model.openInBrowser(project.id) }
                .disabled(rt.status != .running)
            Button("Open Explorer") { model.openExplorer(project.id) }
                .disabled(rt.status != .running)
            ForEach(model.quickLinks(project.id).filter { $0 != .site }) { link in
                Button(link.title) { model.open(link, for: project.id) }
                    .disabled(rt.status != .running)
            }
            Divider()
            Button("Show in WorkerDock") {
                model.selection = project.id
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}
