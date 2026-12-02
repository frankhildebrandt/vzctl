import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

struct ProjectDashboard: View {
    let model: ProjectWindowModel
    let operations: ProjectOperationStore
    let client: SupervisorClient
    let refreshID: Int
    let create, open: () -> Void
    let select: (SupervisorProject) -> Void

    var showVMs, showNetworks, showImages: () -> Void
    var didForget: (String) -> Void
    var localOpenedAt: [String: Date] = [:]
    @Environment(\.language) private var l
    @State private var showsAll = false
    @State private var counts: DashboardCounts?
    @State private var pending: SupervisorProject?
    @State private var forgetting: String?
    @State private var forgetError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if showsAll {
                    Button { showsAll = false } label: { Label("Dashboard", systemImage: "chevron.backward") }
                        .accessibilityIdentifier("dashboard.back")
                } else {
                    Text("Dashboard").font(.title2.bold())
                }
                Spacer()
                Button(l("Ordner öffnen …", "Open folder…"), systemImage: "folder", action: open)
                Button(l("Projekt anlegen …", "Create project…"), systemImage: "plus", action: create)
                    .accessibilityIdentifier("dashboard.create")
            }
            if !showsAll { summary }
            Text(showsAll ? l("Alle Projekte", "All projects") : l("Zuletzt geöffnet", "Recently opened"))
                .font(.headline)
            switch model.inventoryState {
            case .offline(let message), .failed(let message): Label(message, systemImage: "exclamationmark.triangle")
            case .loading: ProgressView().controlSize(.small)
            default: EmptyView()
            }
            if let forgetError { Label(forgetError, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            if model.projects.isEmpty, model.inventoryState == .ready {
                ContentUnavailableView {
                    Label(l("Noch keine Projekte", "No projects yet"), systemImage: "folder")
                } actions: { Button(l("Vorhandenen Projektordner öffnen …", "Open an existing project folder…"), action: open) }
            } else {
                List {
                    if showsAll {
                        ForEach(model.projects) { project in projectRow(project, openedAt: nil) }
                    } else {
                        ForEach(RecentDashboardProject.latest(model.projects, localOpenedAt: localOpenedAt)) { recent in
                            projectRow(recent.project, openedAt: recent.openedAt)
                        }
                    }
                }.listStyle(.inset)
            }
        }.padding(20).frame(maxHeight: .infinity, alignment: .top)
        .task(id: refreshID) {
            while !Task.isCancelled {
                let latest = await client.dashboardCounts()
                guard !Task.isCancelled else { return }
                counts = latest
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        .alert(l("Projekt vergessen?", "Forget project?"), isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { project in
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
            Button(l("Vergessen", "Forget"), role: .destructive) { forget(project) }
        } message: { project in
            Text(l("„\(project.name)“ aus der Registrierung und den zuletzt geöffneten Projekten entfernen? Der Ordner \(project.path) bleibt erhalten.",
                   "Remove “\(project.name)” from the registry and recent projects? The folder at \(project.path) will be kept."))
        }
    }

    private var summary: some View {
        HStack(spacing: 10) {
            metric(l("Projekte", "Projects"), value: model.inventoryState == .ready ? String(model.projects.count) : "—",
                   icon: "folder", id: "projects") { showsAll = true }
            metric(l("Virtuelle Maschinen", "Virtual machines"), value: vmValue, icon: "desktopcomputer",
                   id: "vms", error: counts?.machines.failureDescription, action: showVMs)
            metric(l("Netze", "Networks"), value: nil, icon: "network", id: "networks", action: showNetworks)
            metric("Images", value: counts?.images.successValue.map(String.init) ?? "—", icon: "externaldrive",
                   id: "images", error: counts?.images.failureDescription, action: showImages)
        }
    }

    private var vmValue: String {
        guard let machines = counts?.machines.successValue else { return "—" }
        return l("\(machines.total) · \(machines.active) aktiv", "\(machines.total) · \(machines.active) active")
    }

    private func metric(_ title: String, value: String?, icon: String, id: String,
                        error: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: icon)
                if let value { Text(value).font(.headline.monospacedDigit()) }
                if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.bordered).accessibilityIdentifier("dashboard." + id)
    }

    private func projectRow(_ project: SupervisorProject, openedAt: Date?) -> some View {
        HStack {
            Button { select(project) } label: {
                DashboardProjectRow(project: project, operations: operations.operations(for: project, client: client),
                                    refreshID: refreshID, openedAt: openedAt)
            }.buttonStyle(.plain)
            Button {
                forgetError = nil
                pending = project
            } label: { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless)
            .accessibilityLabel(l("Projekt vergessen: \(project.name)", "Forget project: \(project.name)"))
            .accessibilityIdentifier("dashboard.forget." + project.id)
            .help(l("Projekt vergessen", "Forget project"))
            .disabled(forgetting != nil)
        }
    }

    private func forget(_ project: SupervisorProject) {
        guard forgetting == nil else { return }
        forgetting = project.id
        Task {
            defer { forgetting = nil }
            do {
                try await client.forgetProject(project)
                didForget(project.path)
                model.refresh()
            } catch ProjectForgetError.registryChanged {
                forgetError = l("Der Registrierungseintrag hat sich geändert. Bitte prüfe die Projektliste erneut.",
                                "The registration changed. Please check the project list again.")
                model.refresh()
            } catch {
                forgetError = error.localizedDescription
            }
        }
    }
}

private extension Result {
    var failureDescription: String? {
        if case .failure(let error) = self { return error.localizedDescription }
        return nil
    }
    var successValue: Success? { try? get() }
}

private struct DashboardProjectRow: View {
    let project: SupervisorProject
    let operations: ProjectOperations
    let refreshID: Int
    let openedAt: Date?
    @Environment(\.language) private var l

    var body: some View {
        HStack {
            Image(systemName: "folder")
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name).font(.headline)
                Text(project.path).font(.caption).foregroundStyle(.secondary)
                if let openedAt {
                    Text(openedAt, format: .dateTime.year().month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = operations.statusError {
                    Label(error, systemImage: "exclamationmark.triangle")
                } else if let status = operations.status {
                    Text([phaseLabel(status), healthLabel(status)].compactMap { $0 }.joined(separator: " · "))
                }
                if operations.busy, let operation = operations.operation {
                    Text(operation.rawValue + (operations.job?.progress.map { " · \($0.percent) %" } ?? " …"))
                }
            }
            Spacer()
            Image(systemName: "chevron.forward").foregroundStyle(.secondary)
        }.contentShape(Rectangle()).padding(.vertical, 4)
        .task(id: refreshID) {
            while !Task.isCancelled {
                await operations.refreshStatus()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    private func phaseLabel(_ status: StackStatus) -> String {
        switch status.inventory?.phase {
        case "down": l("Gestoppt", "Stopped")
        case "running": l("Läuft", "Running")
        case "starting": l("Startet", "Starting")
        case "stopping": l("Stoppt", "Stopping")
        case "reconciling": l("Wird abgeglichen", "Reconciling")
        case "partial": l("Läuft teilweise", "Partially running")
        case "failed": l("Fehlgeschlagen", "Failed")
        default: l("Stackzustand unbekannt", "Stack state unknown")
        }
    }

    private func healthLabel(_ status: StackStatus) -> String? {
        switch status.health?.summary.health {
        case "ok": nil
        case "critical": l("Kritischer Dienstzustand", "Critical service health")
        case "degraded": l("Dienstzustand eingeschränkt", "Degraded service health")
        default: l("Dienstzustand unbekannt", "Unknown service health")
        }
    }
}

struct CreateProjectView: View {
    let client: SupervisorClient
    let onCreated: (SupervisorProject) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.language) private var l
    @State private var name = ""
    @State private var parentPath = ""
    @State private var choosing = false
    @State private var submitting = false
    @State private var error: String?
    @State private var createdFolder: URL?

    private var parent: URL? {
        let path = (parentPath as NSString).expandingTildeInPath
        return path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l("Projekt anlegen", "Create project")).font(.title2.bold())
            TextField(l("Projektname", "Project name"), text: $name)
                .accessibilityIdentifier("project.name")
            Text(l("1–63 Kleinbuchstaben, Ziffern oder Bindestriche. Anfang und Ende müssen Buchstaben oder Ziffern sein.", "Use 1–63 lowercase letters, digits or hyphens. Start and end with a letter or digit."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(l("Übergeordneter Ordner", "Parent folder"), text: $parentPath)
                    .accessibilityIdentifier("project.parent")
                Button(l("Auswählen …", "Choose…")) { choosing = true }
                    .accessibilityLabel(l("Übergeordneten Ordner auswählen", "Choose parent folder"))
            }
            if let parent {
                Text(parent.appendingPathComponent(name).appendingPathComponent("hypernetwork.config.yaml").path)
                    .font(.callout).textSelection(.enabled)
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            HStack {
                Spacer()
                Button(createdFolder == nil ? l("Abbrechen", "Cancel") : l("Schließen", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l("Anlegen", "Create")) {
                    guard !submitting, let parent else { return }
                    submitting = true
                    Task {
                        defer { submitting = false }
                        do {
                            let folder = try ProjectScaffold.create(in: parent, name: name)
                            createdFolder = folder
                            onCreated(try await client.openProject(folder: folder))
                        } catch {
                            let location = createdFolder.map {
                                l("Projekt in \($0.path) angelegt. Über „Projektordner öffnen“ erneut registrieren. ",
                                  "Project created at \($0.path). Use “Open project folder” to register it again. ")
                            } ?? ""
                            self.error = location + error.localizedDescription
                        }
                    }
                }
                .accessibilityIdentifier("project.create")
                .keyboardShortcut(.defaultAction)
                .disabled(parent == nil || !ProjectScaffold.accepts(name: name) || createdFolder != nil)
            }
        }
        .disabled(submitting).interactiveDismissDisabled(submitting)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): parentPath = url.path
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .padding(24).frame(width: 440)
    }
}
