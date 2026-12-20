import SwiftUI

/// How this project is started. Everything here is persisted per project.
struct ProjectSettingsView: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var customCommand = ""
    @State private var portText = ""
    @State private var addressText = ""
    @State private var addressResult: AppModel.AddressResult?

    var body: some View {
        let mode = model.effectiveMode(project)

        ScrollView {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionTitle(title: "Run")
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        SettingRow(title: "Run mode", help: "How \(AppInfo.name) starts this project. Auto-detect is right for most.") {
                            Picker("Run mode", selection: Binding(
                                get: { project.runModeOverride },
                                set: { model.setRunMode(project.id, $0) })) {
                                Text("Auto-detect (\(model.info(project.id)?.detectedMode.title ?? "…"))").tag(RunModeKind?.none)
                                ForEach(RunModeKind.allCases) { Text($0.title).tag(RunModeKind?.some($0)) }
                            }
                            .labelsHidden()
                            .tint(Brand.text)
                            .frame(width: 260)
                        }

                        if mode == .custom {
                            Divider().overlay(Brand.borderSoft).padding(.horizontal, Space.m)
                            SettingRow(title: "Command", help: "Runs in the project folder. The address is read from its output.") {
                                TextField("e.g. pnpm run dev", text: $customCommand)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.dMono)
                                    .frame(width: 260)
                                    .onSubmit { model.setCustomCommand(project.id, customCommand) }
                                    .onChange(of: customCommand) { _, v in model.setCustomCommand(project.id, v) }
                            }
                        }

                        if mode == .wrangler || mode == .pages || mode == .cf {
                            Divider().overlay(Brand.borderSoft).padding(.horizontal, Space.m)
                            if let own = model.info(project.id)?.devPort {
                                SettingRow(title: "Port", help: "Set in the project's own config, so \(AppInfo.name) uses it as is.") {
                                    Text(String(own)).font(.dMono).foregroundStyle(Brand.muted)
                                }
                            } else {
                                SettingRow(title: "Port", help: "Allocated from 8787 upward when empty or busy.") {
                                    TextField("auto", text: $portText)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 110)
                                        .onSubmit { commitPort() }
                                }
                            }
                        }
                    }
                }

                if model.settings.localDomains {
                    SectionTitle(title: "Address").padding(.top, Space.l)
                    Card(padding: 0) {
                        VStack(alignment: .leading, spacing: 0) {
                            SettingRow(title: "Local address", help: "https://\(addressPreview).\(model.localTLD)") {
                                HStack(spacing: Space.s) {
                                    TextField(model.addressNames()[project.id] ?? "", text: $addressText)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.dMono)
                                        .frame(width: 200)
                                        .onSubmit(saveAddress)
                                        .onChange(of: addressText) { _, _ in addressResult = nil }
                                    Button("Save", action: saveAddress)
                                        .buttonStyle(.dockPrimary)
                                        .disabled(!addressChanged)
                                }
                            }
                            if let line = addressLine {
                                Label(line.text, systemImage: line.icon)
                                    .font(.dCaption)
                                    .foregroundStyle(line.color)
                                    .padding(.horizontal, Space.m).padding(.bottom, Space.m)
                            }
                        }
                    }
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .appearIn()
        }
        .onAppear {
            customCommand = project.customCommand ?? ""
            portText = project.port.map(String.init) ?? ""
            addressText = project.address ?? ""
        }
        .onDisappear { commitPort() }
    }

    private var addressChanged: Bool {
        let typed = addressText.trimmingCharacters(in: .whitespaces)
        return (typed.isEmpty ? "" : AppModel.slug(typed)) != (project.address ?? "")
    }

    private func saveAddress() {
        guard addressChanged else { return }
        let result = model.setAddress(project.id, addressText)
        addressResult = result
        if case .saved = result { addressText = model.project(project.id)?.address ?? "" }
    }

    /// Success, a conflict, or why the automatic name differs from the project's own.
    private var addressLine: (text: String, icon: String, color: Color)? {
        switch addressResult {
        case .saved(let url):
            return ("Saved. This project now opens at \(url).", "checkmark.circle.fill", Brand.success)
        case .taken(let host, let owner, let fix):
            return ("\(host) is already used by \(owner), so it wasn't saved. \(fix)", "exclamationmark.triangle.fill", Brand.danger)
        case nil:
            return model.addressNote(project.id).map { ($0, "info.circle", Brand.muted) }
        }
    }

    private var addressPreview: String {
        // What the project uses now, until a different name is typed.
        if !addressChanged { return model.addressNames()[project.id] ?? "" }
        let typed = addressText.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? AppModel.slug(model.displayName(project)) : AppModel.slug(typed)
    }

    private func commitPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { model.setPort(project.id, nil) }
        else if let p = Int(trimmed), (1024...65535).contains(p) { model.setPort(project.id, p) }
        else { portText = project.port.map(String.init) ?? "" }
    }
}

/// Title and help on the left, control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    let help: String
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: Space.l) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.dBodyMedium)
                Text(help).font(.dCaption).foregroundStyle(Brand.muted)
            }
            Spacer(minLength: Space.l)
            control()
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.m)
    }
}
