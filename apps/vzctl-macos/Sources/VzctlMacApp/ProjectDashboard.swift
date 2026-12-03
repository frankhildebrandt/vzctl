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
    @Environment(\.workspacePalette) private var palette
    @State private var showsAll = false
    @State private var counts: DashboardCounts?
    @State private var pending: SupervisorProject?
    @State private var forgetting: String?
    @State private var forgetError: NativeMessage?

    var body: some View {
        GeometryReader { area in
            let narrow = area.size.width < 630
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if showsAll {
                        Button { showsAll = false } label: { Label("Dashboard", systemImage: "chevron.backward") }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("dashboard.back")
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) { heading; Spacer(); actions }
                        VStack(alignment: .leading, spacing: 14) { heading; actions }
                    }
                    Divider().overlay(palette.line)
                    if !showsAll {
                        summary(columns: area.size.width < 740 ? 2 : 4)
                        HStack {
                            Text(l("Zuletzt geöffnet", "Recently opened")).font(.title3.bold())
                            Spacer()
                            if model.projects.count > 5 {
                                Button { showsAll = true } label: {
                                    Label(l("Alle Projekte", "All projects"), systemImage: "arrow.forward")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    notices
                    if model.projects.isEmpty, model.inventoryState == .ready {
                        ContentUnavailableView {
                            Label(l("Noch keine Projekte", "No projects yet"), systemImage: "folder")
                        } actions: {
                            Button(l("Vorhandenen Projektordner öffnen …", "Open an existing project folder…"), action: open)
                        }
                        .frame(maxWidth: .infinity)
                        .workspacePanel()
                    } else if !model.projects.isEmpty {
                        projectList(narrow: narrow)
                    }
                }
                .padding(narrow ? 18 : 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(palette.ink)
        .background(palette.canvas)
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
                .accessibilityIdentifier("dashboard.confirm-forget.cancel")
            Button(l("Vergessen", "Forget"), role: .destructive) { forget(project) }
                .accessibilityIdentifier("dashboard.confirm-forget.accept")
        } message: { project in
            Text(l("„\(project.name)“ aus der Registrierung und den zuletzt geöffneten Projekten entfernen? Der Ordner \(project.path) bleibt erhalten.",
                   "Remove “\(project.name)” from the registry and recent projects? The folder at \(project.path) will be kept."))
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 32, weight: .medium)).foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            Text(showsAll ? l("Alle Projekte", "All projects") : "Dashboard")
                .font(.largeTitle.bold()).tracking(-0.7)
                .accessibilityAddTraits(.isHeader)
        }.fixedSize(horizontal: true, vertical: false)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(action: open) {
                Label(l("Ordner öffnen …", "Open folder…"), systemImage: "folder")
                    .foregroundStyle(palette.canvas)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 8))
            }
            .accessibilityIdentifier("dashboard.open-folder")
            Button(action: create) {
                Label(l("Projekt anlegen …", "Create project…"), systemImage: "plus")
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line) }
            }
            .accessibilityIdentifier("dashboard.create")
        }
        .buttonStyle(DashboardButtonStyle(radius: 8))
        .font(.body.weight(.medium))
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var notices: some View {
        switch model.inventoryState {
        case .offline(let message), .failed(let message):
            Label(l.message(message), systemImage: "exclamationmark.triangle")
                .foregroundStyle(palette.warning).textSelection(.enabled)
        case .loading:
            ProgressView().controlSize(.small)
                .accessibilityLabel(l("Projekte werden geladen", "Loading projects"))
        default: EmptyView()
        }
        if let forgetError {
            Label(forgetError.text(l), systemImage: "exclamationmark.triangle")
                .foregroundStyle(palette.danger).textSelection(.enabled)
        }
    }

    private func summary(columns: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: columns),
                  alignment: .leading, spacing: 10) {
            metric(l("Projekte", "Projects"), value: model.inventoryState == .ready ? String(model.projects.count) : "—",
                   icon: "square.3.layers.3d", id: "projects") { showsAll = true }
            let machines = counts?.machines.successValue
            metric(l("Virtuelle Maschinen", "Virtual machines"), value: machines.map { String($0.total) } ?? "—",
                   icon: "desktopcomputer", id: "vms",
                   detail: machines.map { l("\($0.active) aktiv", "\($0.active) active") },
                   error: counts?.machines.failureDescription(l), action: showVMs)
            metric(l("Netze", "Networks"), value: counts?.networks.successValue.map(String.init) ?? "—",
                   icon: "point.3.connected.trianglepath.dotted", id: "networks",
                   error: counts?.networks.failureDescription(l), action: showNetworks)
            metric("Images", value: counts?.images.successValue.map(String.init) ?? "—", icon: "externaldrive",
                   id: "images", error: counts?.images.failureDescription(l), action: showImages)
        }
    }

    private func metric(_ title: String, value: String, icon: String, id: String,
                        detail: String? = nil, error: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: icon).foregroundStyle(palette.accent)
                    Text(title).lineLimit(1).minimumScaleFactor(0.82)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward").font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.muted)
                }.font(.subheadline.weight(.semibold))
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(value).font(.title2.weight(.semibold).monospacedDigit()).foregroundStyle(palette.ink)
                    if let detail { Text(detail).font(.caption.monospacedDigit()).foregroundStyle(palette.muted) }
                }.lineLimit(1).minimumScaleFactor(0.82)
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(palette.warning).lineLimit(2)
                        .help(error)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel(padding: 13)
        }
        .buttonStyle(DashboardButtonStyle(radius: 12))
        .accessibilityLabel(title)
        .accessibilityValue([value, detail, error].compactMap { $0 }.joined(separator: " · "))
        .accessibilityIdentifier("dashboard." + id)
    }

    private func projectList(narrow: Bool) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if showsAll {
                ForEach(model.projects) { project in
                    projectRow(project, openedAt: nil, narrow: narrow)
                    if project.id != model.projects.last?.id { Divider().overlay(palette.line) }
                }
            } else {
                let recent = RecentDashboardProject.latest(model.projects, localOpenedAt: localOpenedAt)
                ForEach(recent) { item in
                    projectRow(item.project, openedAt: item.openedAt, narrow: narrow)
                    if item.id != recent.last?.id { Divider().overlay(palette.line) }
                }
            }
        }.workspacePanel(padding: 5)
    }

    private func projectRow(_ project: SupervisorProject, openedAt: Date?, narrow: Bool) -> some View {
        HStack(spacing: 2) {
            Button { select(project) } label: {
                DashboardProjectRow(project: project, operations: operations.operations(for: project, client: client),
                                    refreshID: refreshID, openedAt: openedAt, narrow: narrow)
            }
            .buttonStyle(DashboardButtonStyle(radius: 8))
            .accessibilityIdentifier("dashboard.open." + project.id)
            .help(project.path)
            Button {
                forgetError = nil
                pending = project
            } label: {
                Image(systemName: "minus.circle").foregroundStyle(palette.muted)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(DashboardButtonStyle(radius: 6))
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
                forgetError = NativeMessage("Der Registrierungseintrag hat sich geändert. Bitte prüfe die Projektliste erneut.",
                                "The registration changed. Please check the project list again.")
                model.refresh()
            } catch {
                forgetError = NativeMessage(error)
            }
        }
    }
}

private extension Result {
    func failureDescription(_ l: NativeLanguage) -> String? {
        if case .failure(let error) = self { return NativeMessage(error).text(l) }
        return nil
    }
    var successValue: Success? { try? get() }
}

private struct DashboardButtonStyle: ButtonStyle {
    let radius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, radius: radius)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat
        @Environment(\.workspacePalette) private var palette
        @Environment(\.isFocused) private var focused
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius)
            configuration.label
                .overlay {
                    if hovered || focused || configuration.isPressed {
                        shape.fill(palette.accent.opacity(configuration.isPressed ? 0.18 : 0.07))
                            .overlay { shape.strokeBorder(palette.accent, lineWidth: focused ? 2 : 1) }
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(shape)
                .onHover { hovered = $0 }
        }
    }
}

private struct DashboardProjectRow: View {
    let project: SupervisorProject
    let operations: ProjectOperations
    let refreshID: Int
    let openedAt: Date?
    let narrow: Bool
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 18, weight: .medium)).foregroundStyle(palette.accent)
                .frame(width: 36, height: 36)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name).font(.headline)
                    .lineLimit(1).truncationMode(.middle)
                Text(verbatim: project.path).font(.caption.monospaced()).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle)
                if narrow {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 7) { phase; date }
                        VStack(alignment: .leading, spacing: 3) { phase; date }
                    }
                }
                statusDetail
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !narrow {
                VStack(alignment: .trailing, spacing: 5) { phase; date }.fixedSize()
            }
            Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                .foregroundStyle(palette.muted).accessibilityHidden(true)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: refreshID) {
            while !Task.isCancelled {
                await operations.refreshStatus()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    @ViewBuilder private var date: some View {
        if let openedAt {
            Text(openedAt, format: .dateTime.year().month().day().hour().minute())
                .font(.caption).foregroundStyle(palette.muted)
        }
    }

    @ViewBuilder private var phase: some View {
        if let status = operations.status, operations.statusError == nil {
            let style: (symbol: String, color: Color) = switch status.inventory?.phase {
            case "running": ("play.circle", palette.positive)
            case "down": ("pause.circle", palette.muted)
            case "starting", "stopping", "reconciling": ("arrow.triangle.2.circlepath", palette.accent)
            case "partial": ("circle.lefthalf.filled", palette.warning)
            case "failed": ("exclamationmark.octagon", palette.danger)
            default: ("questionmark.circle", palette.muted)
            }
            WorkspaceStatusPill(title: status.phaseLabel(l), symbol: style.symbol, color: style.color)
        }
    }

    @ViewBuilder private var statusDetail: some View {
        if let error = operations.statusError {
            Label(error.text(l), systemImage: "exclamationmark.triangle").font(.caption)
                .foregroundStyle(palette.warning)
        } else if let status = operations.status {
            switch status.health?.summary.health {
            case "ok": EmptyView()
            case "critical":
                Label(l("Kritischer Dienstzustand", "Critical service health"), systemImage: "exclamationmark.octagon")
                    .font(.caption).foregroundStyle(palette.danger)
            case "degraded":
                Label(l("Dienstzustand eingeschränkt", "Degraded service health"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(palette.warning)
            default:
                Label(l("Dienstzustand unbekannt", "Unknown service health"), systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(palette.muted)
            }
        }
        if operations.busy, let operation = operations.operation {
            Label(operation.rawValue + (operations.job?.progress.map { " · \($0.percent) %" } ?? " …"),
                  systemImage: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(palette.accent)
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
    @State private var error: NativeMessage?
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
            if let error { Label(error.text(l), systemImage: "exclamationmark.triangle").textSelection(.enabled) }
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
                            let detail = NativeMessage(error)
                            self.error = createdFolder.map {
                                NativeMessage("Projekt in \($0.path) angelegt. Über „Projektordner öffnen“ erneut registrieren.",
                                  "Project created at \($0.path). Use “Open project folder” to register it again.").appending(detail)
                            } ?? detail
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
            case .failure(let failure): error = NativeMessage(failure)
            }
        }
        .padding(24).frame(width: 440)
    }
}
