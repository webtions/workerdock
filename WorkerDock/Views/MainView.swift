import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 340)
        } detail: {
            Group {
                if let id = model.selection, model.project(id) != nil {
                    ProjectDetailView(projectID: id)
                        .id(id)
                } else {
                    EmptyStateView()
                }
            }
            .background(Brand.background)
        }
        .tint(Brand.accent)
        .focusEffectDisabled()
        .toolbarBackground(.hidden, for: .windowToolbar)
        .onAppear { model.windowVisibilityChanged(true) }
        .onDisappear { model.windowVisibilityChanged(false) }
    }
}

struct EmptyStateView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: Space.l) {
            Icon("cloud", size: IconSize.xl).foregroundStyle(Brand.accent)
            VStack(spacing: Space.xs) {
                Text("Add your Workers").font(.dTitle)
                Text("Choose a folder that contains your Wrangler projects, for example ~/Sites.\n\(AppInfo.name) finds them all and keeps them in one place.")
                    .font(.dBody).multilineTextAlignment(.center).foregroundStyle(Brand.muted)
            }
            HStack(spacing: Space.s) {
                Button { addRoot(model) } label: { Label { Text("Add Root Folder") } icon: { Icon("folder-plus", size: IconSize.sm) } }
                    .buttonStyle(.dockPrimary)
                Button { addProject(model) } label: { Label { Text("Add Single Project") } icon: { Icon("plus", size: IconSize.sm) } }
                    .buttonStyle(.dockSecondary)
            }
            VStack(alignment: .leading, spacing: Space.s) {
                trustRow("eye", "Reads your project folders to find wrangler configs.")
                trustRow("shield-check", "Never changes your files, and never installs anything.")
                trustRow("cloud", "Everything stays on your Mac.")
                trustRow("folder-open", "macOS may ask to allow access to folders like Documents. Choose Allow.")
            }
            .padding(.top, Space.s)
        }
        .appearIn()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private func trustRow(_ icon: String, _ text: String) -> some View {
    HStack(spacing: Space.s) {
        Icon(icon, size: IconSize.sm).foregroundStyle(Brand.muted).frame(width: IconSize.sm)
        Text(text).font(.dCaption).foregroundStyle(Brand.muted)
    }
}

@MainActor func addRoot(_ model: AppModel) {
    if let path = chooseFolder(prompt: "Add Folder", message: "Choose a folder to scan for Wrangler projects") {
        model.addRoot(path)
    }
}

@MainActor func addProject(_ model: AppModel) {
    if let path = chooseFolder(prompt: "Add Project", message: "Choose a project folder containing a wrangler config"),
       let error = model.addProjectFolder(path) {
        showError(error)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    /// The one row the mouse is over. A single value for the whole list, so a stale highlight can't linger.
    @State private var hoveredID: String?
    @FocusState private var searchFocused: Bool
    /// Repos the user opened in the sidebar, remembered between launches (newline-separated paths).
    @AppStorage("expandedRepos") private var expandedRaw = ""
    private var expanded: Set<String> { Set(expandedRaw.split(separator: "\n").map(String.init)) }

    private var filtered: [Project] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.visibleProjects }
        return model.visibleProjects.filter { model.displayName($0).localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        @Bindable var model = model
        let projects = filtered
        // Group over every visible project first, so a repo is decided once and never splits between sections.
        let entries = model.groupedEntries(model.visibleProjects)
        let favoriteIDs = Set(entries.filter(model.isFavorite).flatMap(\.projectIDs))
        let favEntries = entries.filter(model.isFavorite)
        let restEntries = entries.filter { !model.isFavorite($0) }
        // While searching, show matches flat so nothing hides inside a closed group.
        let favorites: [SidebarItem] = query.isEmpty ? flatten(favEntries)
            : projects.filter { favoriteIDs.contains($0.id) }.map { .project($0, nested: false) }
        let items: [SidebarItem] = query.isEmpty ? flatten(restEntries)
            : projects.filter { !favoriteIDs.contains($0.id) }.map { .project($0, nested: false) }
        let visibleIDs = favorites.compactMap(\.projectID) + items.compactMap(\.projectID)
        let activeIDs = projects.filter { model.runtime($0.id).status.isActive }.map(\.id)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !favorites.isEmpty {
                    sectionHeader("Favorites", count: favorites.filter(\.isTopLevel).count)
                    ForEach(favorites) { itemView($0) }
                }
                if !items.isEmpty {
                    // The count matches the rows shown when groups are closed.
                    sectionHeader("Projects", count: items.filter(\.isTopLevel).count)
                    ForEach(items) { itemView($0) }
                }
            }
            .padding(.horizontal, Space.s)
            .padding(.bottom, Space.m)
            .animation(.easeOut(duration: 0.2), value: items.map(\.id))
        }
        .scrollContentBackground(.hidden)
        .background(Brand.sidebar)
        .onHover { if !$0 { hoveredID = nil } }
        .onChange(of: visibleIDs) { _, _ in hoveredID = nil }
        .onChange(of: model.selection, initial: true) { _, id in openGroup(containing: id) }
        // A Worker that starts (here, from the menu bar or a terminal) opens its group so it's in view.
        .onChange(of: activeIDs) { old, new in
            for id in Set(new).subtracting(old) { openGroup(containing: id) }
        }
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { direction in
            let ids = visibleIDs
            guard !ids.isEmpty else { return }
            let current = model.selection.flatMap { ids.firstIndex(of: $0) } ?? -1
            switch direction {
            case .down: model.selection = ids[min(ids.count - 1, current + 1)]
            case .up: model.selection = ids[max(0, current - 1)]
            default: break
            }
        }
        .overlay {
            if projects.isEmpty {
                VStack(spacing: Space.s) {
                    Icon("folder-search", size: IconSize.lg).foregroundStyle(Brand.faint)
                    Text(query.isEmpty ? "No projects" : "No matches").font(.dBody).foregroundStyle(Brand.muted)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { searchField }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    @ViewBuilder private func itemView(_ item: SidebarItem) -> some View {
        switch item {
        case .group(let g):
            RepoGroupRow(group: g, open: expanded.contains(g.repo), hoveredID: $hoveredID) { toggle(g.repo) }
                .contextMenu { RepoContextMenu(group: g) }
        case let .project(p, nested):
            row(p, inGroup: nested).padding(.leading, nested ? Space.l : 0)
        }
    }

    private func flatten(_ entries: [ProjectEntry]) -> [SidebarItem] {
        entries.flatMap { e -> [SidebarItem] in
            switch e {
            case .single(let p): return [.project(p, nested: false)]
            case .group(let g):
                return [.group(g)] + (expanded.contains(g.repo) ? g.projects.map { .project($0, nested: true) } : [])
            }
        }
    }

    private func toggle(_ repo: String) {
        var set = expanded
        if set.contains(repo) { set.remove(repo) } else { set.insert(repo) }
        withAnimation(.easeOut(duration: 0.15)) { expandedRaw = set.sorted().joined(separator: "\n") }
    }

    /// Opens the group holding this project, so a selected or starting Worker is never hidden.
    private func openGroup(containing id: String?) {
        guard let id, let repo = model.info(id)?.repoRoot, !expanded.contains(repo),
              model.visibleProjects.filter({ model.info($0.id)?.repoRoot == repo }).count > 1 else { return }
        toggle(repo)
    }

    /// Add, Rescan and Settings live together at the bottom of the sidebar, like Xcode and Finder.
    private var footer: some View {
        @Bindable var model = model
        return HStack(spacing: Space.xs) {
            Menu {
                Button { addRoot(model) } label: { Label("Add Root Folder…", systemImage: "folder.badge.plus") }
                Button { addProject(model) } label: { Label("Add Single Project…", systemImage: "plus") }
                if model.hasHiddenProjects {
                    Divider()
                    Toggle("Show Hidden Projects", isOn: $model.showHidden)
                }
            } label: {
                Icon("plus", size: IconSize.md)
            }
            .menuStyle(.button)
            .buttonStyle(DockIconButtonStyle(size: 28))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add project or folder")

            // Rescan sits next to Add; while a scan runs the same spot shows its progress.
            Group {
                if model.isScanning {
                    ProgressView().controlSize(.small).frame(width: 28, height: 28)
                } else {
                    Button { model.rescan() } label: { Icon("refresh-cw", size: IconSize.md) }
                        .buttonStyle(DockIconButtonStyle(size: 28))
                        .disabled(model.roots.isEmpty)
                        .help(model.roots.isEmpty ? "Add a root folder to rescan" : "Rescan folders (⇧⌘R)")
                }
            }
            if model.isScanning {
                Text("Scanning…").font(.dCaption).foregroundStyle(Brand.muted)
            }
            Spacer()
            SettingsLink { Icon("settings", size: IconSize.md) }
                .buttonStyle(DockIconButtonStyle(size: 28))
                .help("Settings (⌘,)")
        }
        .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
        .background(Brand.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(Brand.border).frame(height: 1) }
    }

    private var searchField: some View {
        HStack(spacing: Space.s) {
            Icon("search", size: IconSize.sm).foregroundStyle(Brand.faint)
            TextField("Search", text: $query).textFieldStyle(.plain).font(.dBody).focused($searchFocused)
            if !query.isEmpty {
                Button { query = "" } label: { Icon("x", size: 12) }.buttonStyle(.plain).foregroundStyle(Brand.faint)
            }
        }
        .padding(.horizontal, Space.m).frame(height: 30)
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(searchFocused ? Brand.accent.opacity(0.6) : Brand.border, lineWidth: 1))
        .animation(.easeOut(duration: 0.15), value: searchFocused)
        .padding(.horizontal, Space.m).padding(.bottom, Space.s)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).font(.dLabel).textCase(.uppercase).tracking(0.6)
            Spacer()
            Text("\(count)").font(.dLabel).monospacedDigit().contentTransition(.numericText())
                .frame(width: 22, alignment: .center)   // same column and width as the status dots below
        }
        .foregroundStyle(Brand.faint)
        .padding(.horizontal, Space.m).padding(.top, Space.m).padding(.bottom, Space.xs)
    }

    private func row(_ project: Project, inGroup: Bool = false) -> some View {
        SidebarRow(project: project, selected: model.selection == project.id, hoveredID: $hoveredID, canFavorite: !inGroup)
            .contextMenu { SidebarContextMenu(project: project, canFavorite: !inGroup) }
            .transition(.opacity)
    }
}

struct SidebarRow: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let selected: Bool
    @Binding var hoveredID: String?
    /// Workers inside a repo group are starred through the repo, not one by one.
    var canFavorite = true
    private var hover: Bool { hoveredID == project.id }
    /// Read from the model, not the copy this row was created with: a row that moves between sections can hold a stale copy.
    private var isFavorite: Bool { model.project(project.id)?.isFavorite ?? project.isFavorite }

    var body: some View {
        let rt = model.runtime(project.id)
        let info = model.info(project.id)
        let active = rt.status.isActive
        HStack(spacing: Space.m) {
            // Only this part selects the row. The buttons on the right take their own clicks, so the star can't be swallowed.
            HStack(spacing: Space.m) {
                KindIcon(badge: ProjectKind.primary(info), size: IconSize.md)
                    .foregroundStyle(project.hidden ? Brand.faint : (active ? Brand.text : Brand.muted))
                    .frame(width: IconSize.md)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.displayName(project))
                        .font(.dBodyMedium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(project.hidden ? Brand.muted : Brand.text)
                    Text(subtitle(rt, info))
                        .font(.dCaption).foregroundStyle(Brand.muted).lineLimit(1)
                }
                Spacer(minLength: Space.xs)
            }
            .contentShape(Rectangle())
            .onTapGesture { model.selection = project.id }
            if hover {
                HStack(spacing: 2) {
                    if canFavorite {
                        Button { model.setFavorite(project.id, !isFavorite) } label: {
                            Icon(isFavorite ? "star-filled" : "star", size: 12)
                                .foregroundStyle(isFavorite ? Brand.warning : Brand.muted)
                        }
                        .buttonStyle(DockIconButtonStyle(size: 22))
                        .help(isFavorite ? "Remove from Favorites" : "Add to Favorites")
                    }
                    if rt.status != .starting {
                        Button { active ? model.stop(project.id) : model.start(project.id) } label: {
                            Icon(active ? "square" : "play", size: 12)
                        }
                        .buttonStyle(DockIconButtonStyle(size: 22))
                        .help(active ? "Stop" : "Start")
                    }
                }
                .transition(.opacity)
            } else {
                StatusDot(status: rt.status, size: 7)
                    .frame(width: 22, height: 22)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, Space.m).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .fill(selected ? Brand.selection : (hover ? Brand.hover : .clear)))
        .onHover { inside in
            if inside { hoveredID = project.id } else if hoveredID == project.id { hoveredID = nil }
        }
        .animation(.easeOut(duration: 0.12), value: selected)
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func subtitle(_ rt: ProjectRuntime, _ info: ProjectInfo?) -> String {
        if let port = rt.port, rt.status == .running { return "localhost:\(port)" }
        switch rt.status {
        case .starting: return "Starting…"
        case .error: return "Failed to start"
        default:
            let kind = ProjectKind.primary(info).name
            // The row shows the repo's name; say which Worker it runs.
            return model.soleWorkerRepo(project) != nil ? "\(project.name) · \(kind)" : kind
        }
    }
}

struct SidebarContextMenu: View {
    @Environment(AppModel.self) private var model
    let project: Project
    var canFavorite = true

    var body: some View {
        let active = model.runtime(project.id).status.isActive
        Button(active ? "Stop" : "Start") { active ? model.stop(project.id) : model.start(project.id) }
        if canFavorite {
            let isFavorite = model.project(project.id)?.isFavorite ?? project.isFavorite
            Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") { model.setFavorite(project.id, !isFavorite) }
        }
        Button("Reveal in Finder") { model.reveal(project.id) }
        Divider()
        Button(project.hidden ? "Show Project" : "Hide Project") { model.setHidden(project.id, !project.hidden) }
        if project.rootPath == nil {
            Button("Remove Project", role: .destructive) { model.removeManual(project.id) }
        }
    }
}

enum SidebarItem: Identifiable {
    case group(ProjectGroup)
    case project(Project, nested: Bool)

    var id: String {
        switch self {
        case .group(let g): return g.id
        case let .project(p, _): return p.id
        }
    }
    var projectID: String? { if case let .project(p, _) = self { return p.id } else { return nil } }
    var isTopLevel: Bool { if case let .project(_, nested) = self { return !nested } else { return true } }
}

/// A git checkout holding several Workers. Same layout as a project row: folder icon, name,
/// how many run, and the status dot in the same column. Click to show or hide its Workers.
struct RepoGroupRow: View {
    @Environment(AppModel.self) private var model
    let group: ProjectGroup
    let open: Bool
    @Binding var hoveredID: String?
    let action: () -> Void
    private var hover: Bool { hoveredID == group.id }

    var body: some View {
        let running = model.runningCount(in: group)
        let status = model.groupStatus(group)
        HStack(spacing: Space.m) {
            Icon(open ? "folder-open" : "folder", size: IconSize.md)
                .foregroundStyle(running > 0 ? Brand.text : Brand.muted)
                .frame(width: IconSize.md)
            VStack(alignment: .leading, spacing: 1) {
                Text(group.name).font(.dBodyMedium).lineLimit(1).truncationMode(.middle).foregroundStyle(Brand.text)
                Text(running > 0 ? "\(running) of \(group.projects.count) running" : "\(group.projects.count) Workers")
                    .font(.dCaption).foregroundStyle(Brand.muted).lineLimit(1)
            }
            Spacer(minLength: Space.xs)
            // Same trailing layout as a project row: star and an action button 2pt apart on hover, the dot otherwise.
            if hover {
                let starred = model.isFavorite(.group(group))
                HStack(spacing: 2) {
                    Button { model.setFavorite(group, !starred) } label: {
                        Icon(starred ? "star-filled" : "star", size: 12)
                            .foregroundStyle(starred ? Brand.warning : Brand.muted)
                    }
                    .buttonStyle(DockIconButtonStyle(size: 22))
                    .help(starred ? "Remove from Favorites" : "Add to Favorites")
                    Button(action: action) {
                        Icon("chevron-right", size: 12).rotationEffect(.degrees(open ? 90 : 0))
                    }
                    .buttonStyle(DockIconButtonStyle(size: 22))
                    .help(open ? "Hide Workers" : "Show Workers")
                }
                .transition(.opacity)
            } else {
                StatusDot(status: status, size: 7)
                    .frame(width: 22, height: 22)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, Space.m).padding(.vertical, 6)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(hover ? Brand.hover : .clear))
        .onTapGesture(perform: action)
        .onHover { inside in
            if inside { hoveredID = group.id } else if hoveredID == group.id { hoveredID = nil }
        }
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(.easeOut(duration: 0.15), value: open)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(open ? "Hide its Workers" : "Show its Workers")
    }
}

struct RepoContextMenu: View {
    @Environment(AppModel.self) private var model
    let group: ProjectGroup

    var body: some View {
        let starred = model.isFavorite(.group(group))
        Button(starred ? "Remove from Favorites" : "Add to Favorites") { model.setFavorite(group, !starred) }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: group.repo)]) }
    }
}
