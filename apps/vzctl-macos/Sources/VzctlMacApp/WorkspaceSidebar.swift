import SupervisorKit
import SwiftUI

struct WorkspaceSidebar: View {
    let model: ProjectWindowModel
    let page: WorkspacePage
    let saving: Bool
    let navigate: (WorkspacePage, SupervisorProject?) -> Void
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l

    var body: some View {
        VStack(spacing: 0) {
            Button { navigate(.dashboard, nil) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.3.layers.3d")
                        .font(.system(size: 27, weight: .semibold)).foregroundStyle(palette.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("vzctl").font(.title2.weight(.bold))
                        Text("Dashboard").font(.caption).foregroundStyle(palette.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(page == .dashboard ? palette.accent.opacity(0.10) : .clear,
                            in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("vzctl – Dashboard")
            .accessibilityIdentifier("workspace.dashboard")
            .help("Dashboard")
            .padding(.horizontal, 8).padding(.vertical, 5)

            List(selection: selection) {
                if let project = model.selectedProject {
                    Section {
                        row(l("Betrieb", "Operations"), "play.square", "workspace.project." + project.id,
                            .project(project.id), project)
                        row(l("Virtuelle Maschinen", "Virtual machines"), "desktopcomputer", "workspace.project-vms",
                            .projectVMs(project.id), project)
                        row(l("Netze", "Networks"), "network", "workspace.networks", .networks, project)
                        row(l("Topologie", "Topology"), "point.3.connected.trianglepath.dotted",
                            "workspace.topology-nav", .topology, project)
                        row(l("Container", "Containers"), "shippingbox", "workspace.containers", .containers, project)
                        row(l("Projekt-Debug", "Project debug"), "ladybug", "nav.debug", .debug, project)
                        row("OIDC", "key", "nav.uplink", .uplink, project)
                    } header: {
                        Label(project.name, systemImage: "square.3.layers.3d")
                            .foregroundStyle(palette.accent)
                            .help(project.path)
                    }
                }
                Section {
                    row(l("Zuletzt geöffnet", "Recent projects"), "clock", "nav.recent", .recent)
                    ForEach(model.projects.filter { $0.id != model.selectedProject?.id }) { project in
                        row(project.name, "folder", "workspace.project." + project.id, .project(project.id), project)
                            .help(project.path)
                    }
                } header: { Text(l("Projekte", "Projects")).foregroundStyle(palette.muted) }
                Section {
                    row(l("Alle VMs", "All VMs"), "desktopcomputer", "workspace.show-vms", .inventory)
                    if model.selectedProject == nil {
                        row(l("Netze", "Networks"), "network", "workspace.networks", .networks)
                    }
                    row("Images", "externaldrive", "workspace.images", .images, model.selectedProject)
                } header: { Text("Host").foregroundStyle(palette.muted) }
                Section {
                    row("Doctor", "stethoscope", "nav.doctor", .doctor, model.selectedProject)
                    row(l("Fehler dieser Sitzung", "Session errors"), "exclamationmark.triangle",
                        "nav.errors", .errors, model.selectedProject)
                } header: { Text(l("Diagnose", "Diagnostics")).foregroundStyle(palette.muted) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            Divider().padding(.horizontal, 14)
            HStack {
                row(l("Einstellungen", "Settings"), "gearshape", "nav.settings", .settings, model.selectedProject)
                    .padding(8)
                    .background(page == .settings ? palette.accent.opacity(0.14) : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
        }
        .background(LinearGradient(colors: [palette.accent.opacity(0.075), palette.canvas],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .disabled(saving)
    }

    private var selection: Binding<WorkspacePage?> {
        Binding(get: { page }, set: { destination in
            guard let destination, destination != page else { return }
            switch destination {
            case .dashboard, .inventory, .recent: navigate(destination, nil)
            case .project(let id), .projectVMs(let id):
                if let project = model.projects.first(where: { $0.id == id }) { navigate(destination, project) }
            default: navigate(destination, model.selectedProject)
            }
        })
    }

    private func row(_ title: String, _ symbol: String, _ id: String,
                     _ destination: WorkspacePage, _ project: SupervisorProject? = nil) -> some View {
        Button { navigate(destination, project) } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 19)
                    .foregroundStyle(page == destination ? palette.accent : palette.muted)
                Text(title)
                    .foregroundStyle(palette.ink)
                    .font(.body.weight(page == destination ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background {
                if page == destination {
                    RoundedRectangle(cornerRadius: 6).fill(palette.surface.mix(with: palette.accent, by: 0.21))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 1, trailing: 8))
        .tag(destination)
        .accessibilityIdentifier(id)
    }
}
