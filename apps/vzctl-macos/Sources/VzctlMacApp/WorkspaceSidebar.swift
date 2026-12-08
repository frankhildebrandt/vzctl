import SupervisorKit
import SwiftUI

struct WorkspaceSidebar: View {
    let model: ProjectWindowModel
    let page: WorkspacePage
    let saving: Bool
    var monitor: HostMonitor?
    var errorCount = 0
    var send: (WorkspaceIntent) -> Void = { _ in }
    let navigate: (WorkspacePage, SupervisorProject?) -> Void
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        VStack(spacing: 0) {
            brand
            List {
                if let project = model.selectedProject { projectSection(project) }
                Section {
                    row(l("Zuletzt geöffnet", "Recent projects"), "clock", "nav.recent", .recent)
                    ForEach(model.projects.filter { $0.id != model.selectedProject?.id }) { project in
                        projectRow(project)
                    }
                } header: { header(l("Projekte", "Projects")) }
                Section {
                    row(l("Alle VMs", "All VMs"), "desktopcomputer", "workspace.show-vms", .inventory)
                    if model.selectedProject == nil {
                        row(l("Netze", "Networks"), "network", "workspace.networks", .networks)
                    }
                    row("Images", "externaldrive", "workspace.images", .images, model.selectedProject)
                    row("Default-Docker", WorkspaceSymbol.container, "workspace.default-docker", .defaultDocker, model.selectedProject)
                } header: { header("Host") }
                Section {
                    row("Doctor", "stethoscope", "nav.doctor", .doctor, model.selectedProject)
                    row(l("Fehler dieser Sitzung", "Session errors"), "exclamationmark.triangle",
                        "nav.errors", .errors, model.selectedProject, badge: errorCount)
                } header: { header(l("Diagnose", "Diagnostics")) }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider().padding(.horizontal, 14)
            row(l("Einstellungen", "Settings"), "gearshape", "nav.settings", .settings, model.selectedProject)
                .padding(.horizontal, 8).padding(.vertical, 6)
        }
        .background(LinearGradient(colors: [palette.accent.opacity(0.075), palette.canvas],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .disabled(saving)
    }

    /// The way out of a project. Deeper pages carry their own Back.
    private var brand: some View {
        Button { navigate(.dashboard, nil) } label: {
            HStack(spacing: 10) {
                Image(systemName: "square.3.layers.3d")
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(palette.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("vzctl").font(.title3.weight(.bold)).foregroundStyle(palette.ink)
                    Text("Dashboard").font(.caption).foregroundStyle(palette.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(page == .dashboard ? palette.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("vzctl – Dashboard")
        .accessibilityIdentifier("workspace.dashboard")
        .help("Dashboard (⌘0)")
        .padding(.horizontal, 8).padding(.vertical, 5)
    }

    private func projectSection(_ project: SupervisorProject) -> some View {
        Section {
            ForEach(Array(ProjectDestination.all(project).enumerated()), id: \.element.id) { index, item in
                row(l(item.german, item.english), item.symbol, item.id, item.page, project,
                    badge: badge(item.page, project))
                    .help("\(l(item.german, item.english)) (⌘\(index + 1))")
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "square.3.layers.3d").accessibilityHidden(true)
                Text(project.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let monitor { ProjectToneDot(tone: monitor.operations(for: project).tone) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(palette.accent)
            .padding(.trailing, 6)
            .help(project.path)
            .contextMenu { projectMenu(project) }
        }
    }

    @ViewBuilder private func projectRow(_ project: SupervisorProject) -> some View {
        let destination = WorkspacePage.project(project.id)
        Button { navigate(destination, project) } label: {
            HStack(spacing: 8) {
                if let monitor { ProjectToneDot(tone: monitor.operations(for: project).tone).frame(width: 19) }
                else { Image(systemName: "folder").frame(width: 19).foregroundStyle(palette.muted) }
                Text(project.name).foregroundStyle(palette.ink).lineLimit(1).truncationMode(.middle)
            }
            .modifier(SidebarRow(selected: page == destination))
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(SidebarRow.insets)
        .help(project.path)
        .contextMenu { projectMenu(project) }
        .accessibilityIdentifier("workspace.project." + project.id)
    }

    @ViewBuilder private func projectMenu(_ project: SupervisorProject) -> some View {
        if let monitor {
            ProjectMenuItems(project: project, operations: monitor.operations(for: project), send: send)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title).foregroundStyle(palette.muted)
    }

    /// Running VMs, and Git sources with an update (via `stack.sources.*` events).
    private func badge(_ page: WorkspacePage, _ project: SupervisorProject) -> Int {
        switch page {
        case .projectVMs: monitor?.operations(for: project).status?.runningVMCount ?? 0
        case .sources: monitor?.sourceUpdates[project.id] ?? 0
        default: 0
        }
    }

    private func row(_ title: String, _ symbol: String, _ id: String, _ destination: WorkspacePage,
                     _ project: SupervisorProject? = nil, badge: Int = 0) -> some View {
        Button { navigate(destination, project) } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 19)
                    .foregroundStyle(page == destination ? palette.accent : palette.muted)
                Text(title)
                    .foregroundStyle(palette.ink)
                    .fontWeight(page == destination ? .medium : .regular)
                    .lineLimit(1)
                if badge > 0 {
                    Spacer(minLength: 4)
                    Text(String(badge)).font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
                }
            }
            .modifier(SidebarRow(selected: page == destination))
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(SidebarRow.insets)
        .accessibilityIdentifier(id)
    }
}

/// The selection follows the theme. Every row is a button with a shortcut.
private struct SidebarRow: ViewModifier {
    static let insets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
    let selected: Bool
    @Environment(\.workspacePalette) private var palette
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6).fill(palette.surface.mix(with: palette.accent, by: 0.21))
                } else if hovered {
                    RoundedRectangle(cornerRadius: 6).fill(palette.accent.opacity(0.07))
                }
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
