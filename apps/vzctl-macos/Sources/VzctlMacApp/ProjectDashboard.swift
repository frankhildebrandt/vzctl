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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Projekte").font(.title2.bold())
                Spacer()
                Button("Projekt anlegen …", systemImage: "plus", action: create)
                    .accessibilityIdentifier("dashboard.create")
            }
            switch model.inventoryState {
            case .offline(let message), .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
            case .loading: ProgressView().controlSize(.small)
            default: EmptyView()
            }
            if model.projects.isEmpty && model.inventoryState == .ready {
                ContentUnavailableView {
                    Label("Noch keine Projekte", systemImage: "folder")
                } actions: { Button("Vorhandenen Projektordner öffnen …", action: open) }
            } else {
                List(model.projects) { project in
                    Button { select(project) } label: {
                        DashboardProjectRow(project: project, operations: operations.operations(for: project, client: client),
                                            refreshID: refreshID)
                    }.buttonStyle(.plain)
                }.listStyle(.inset)
            }
        }.padding(20).frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct DashboardProjectRow: View {
    let project: SupervisorProject
    let operations: ProjectOperations
    let refreshID: Int

    var body: some View {
        HStack {
            Image(systemName: "folder")
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name).font(.headline)
                Text(project.path).font(.caption).foregroundStyle(.secondary)
                if let error = operations.statusError {
                    Label(error, systemImage: "exclamationmark.triangle")
                } else if let status = operations.status {
                    Text([status.phaseLabel, healthLabel(status)].compactMap { $0 }.joined(separator: " · "))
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

    private func healthLabel(_ status: StackStatus) -> String? {
        switch status.health?.summary.health {
        case "ok": nil
        case "critical": "Kritischer Dienstzustand"
        case "degraded": "Dienstzustand eingeschränkt"
        default: "Dienstzustand unbekannt"
        }
    }
}

struct CreateProjectView: View {
    let client: SupervisorClient
    let onCreated: (SupervisorProject) -> Void
    @Environment(\.dismiss) private var dismiss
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
            Text("Projekt anlegen").font(.title2.bold())
            TextField("Projektname", text: $name)
                .accessibilityIdentifier("project.name")
            Text("1–63 Kleinbuchstaben, Ziffern oder Bindestriche. Anfang und Ende müssen Buchstaben oder Ziffern sein.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("Übergeordneter Ordner", text: $parentPath)
                    .accessibilityIdentifier("project.parent")
                Button("Auswählen …") { choosing = true }
                    .accessibilityLabel("Übergeordneten Ordner auswählen")
            }
            if let parent {
                Text(parent.appendingPathComponent(name).appendingPathComponent("hypernetwork.config.yaml").path)
                    .font(.callout).textSelection(.enabled)
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            HStack {
                Spacer()
                Button(createdFolder == nil ? "Abbrechen" : "Schließen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Anlegen") {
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
                                "Projekt in \($0.path) angelegt. Über „Projektordner öffnen“ erneut registrieren. "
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
