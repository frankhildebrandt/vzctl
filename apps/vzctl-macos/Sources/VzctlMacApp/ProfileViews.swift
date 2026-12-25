import AppKit
import SupervisorKit
import SwiftUI
import UniformTypeIdentifiers

private extension ProfileError {
    func message(_ l: NativeLanguage) -> String {
        switch self {
        case .unreadable: l("Die Profildatei ist nicht lesbar.", "The profile file could not be read.")
        case .tooLarge: l("Die Profildatei ist größer als 4 MiB.", "The profile exceeds 4 MiB.")
        case .invalidJSON: l("Die Datei enthält kein gültiges UTF-8-JSON.", "The file must contain valid UTF-8 JSON.")
        case .invalidVersion: l("Die Profilversion fehlt oder ist ungültig. Erwartet wird Version 1.",
                                "The profile version is missing or invalid. Expected version 1.")
        case .unsupportedVersion(let version): l("Profilversion \(version) wird nicht unterstützt. Erwartet wird Version 1.",
                                                "Profile version \(version) is unsupported. Expected version 1.")
        case .invalidProject: l("Die Projektliste enthält ungültige Daten.", "The project list contains invalid data.")
        case .invalidSettings: l("Die Sprache oder das Farbschema ist ungültig.", "The language or theme is invalid.")
        }
    }
}

struct ProfileImportButton: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(NativePreferences.self) private var preferences
    @Environment(\.language) private var l
    @State private var choosing = false
    @State private var busy = false
    @State private var result: Result<Void, ProfileError>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(l("Tauri-Profil importieren …", "Import Tauri profile…"), systemImage: "square.and.arrow.down") {
                choosing = true
            }
            .disabled(busy)
            .accessibilityIdentifier("profile.import")
            switch result {
            case .success:
                Label(l("Profil eingelesen.", "Profile imported."), systemImage: "checkmark")
                    .accessibilityIdentifier("profile.success")
            case .failure(let error):
                Label(error.message(l), systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("profile.error")
            case nil: EmptyView()
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { selection in
            do {
                let url = try selection.get()
                busy = true
                result = nil
                Task {
                    defer { busy = false }
                    do {
                        let profile = try await Task.detached(priority: .userInitiated) {
                            let scoped = url.startAccessingSecurityScopedResource()
                            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                            return try UIProfile.read(from: url)
                        }.value
                        recent.apply(profile, preferences: preferences)
                        result = .success(())
                    } catch { result = .failure(error as? ProfileError ?? .unreadable) }
                }
            } catch let error as CocoaError where error.code == .userCancelled { return }
            catch { result = .failure(.unreadable) }
        }
    }
}

/// Recently opened project folders, including ones the supervisor does not
/// know right now. A row opens the project or asks for a moved folder.
struct RecentProjectsView: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(\.language) private var l
    let open: (RecentProject) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Zuletzt geöffnet", "Recent projects"), symbol: "clock",
                       detail: l("Auch Projekte, die der Supervisor gerade nicht kennt.", "Including projects the supervisor does not currently know."))
            if recent.projects.isEmpty {
                ContentUnavailableView(l("Keine zuletzt geöffneten Projekte", "No recent projects"), systemImage: "folder",
                                       description: Text(l("Öffne einen Ordner mit hypernetwork.config.yaml (⌘O).", "Open a folder with hypernetwork.config.yaml (⌘O).")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    WorkspaceListPanel {
                        ForEach(recent.projects) { project in RecentProjectRow(project: project, open: open) }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// One recent project. Its folder is checked whenever the app becomes active;
/// a missing folder turns the row click into "Locate folder".
private struct RecentProjectRow: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @Environment(\.scenePhase) private var phase
    let project: RecentProject
    let open: (RecentProject) -> Void
    @State private var available: Bool?
    @State private var choosing = false
    @State private var invalidFolder = false

    private var folder: URL { URL(fileURLWithPath: project.path, isDirectory: true) }
    private var missing: Bool { available == false }

    var body: some View {
        WorkspaceListRow(identifier: (missing ? "recent.locate." : "recent.open.") + project.path,
                         open: missing ? { choosing = true } : openProject) {
            label
        } actions: {
            menuItems
        }
        .task(id: phase) {
            let folder = self.folder
            let exists = await Task.detached { RecentProject.isAvailable(folder) }.value
            if !Task.isCancelled { available = exists }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { selection in
            do { try recent.relocate(project, to: selection.get()) }
            catch let error as CocoaError where error.code == .userCancelled { return }
            catch { invalidFolder = true }
        }
        .alert(l("Ordner nicht zugeordnet", "Folder could not be located"), isPresented: $invalidFolder) {
            Button("OK") {}
        } message: { Text(l.message("invalidFolder")) }
    }

    private var label: some View {
        HStack(spacing: 10) {
            WorkspaceRowSymbol(symbol: missing ? "folder.badge.questionmark" : "folder")
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: project.name).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                Text(verbatim: project.path).font(.callout).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle)
                if missing {
                    Text(l("Projektordner fehlt oder ist ungültig", "Project folder missing or invalid"))
                        .font(.callout).foregroundStyle(palette.warning)
                }
            }
        }
        .help(project.path)
    }

    @ViewBuilder private var menuItems: some View {
        if missing {
            Button(l("Ordner zuordnen …", "Locate folder…"), systemImage: "folder.badge.questionmark") { choosing = true }
        } else {
            Button(l("Öffnen", "Open"), systemImage: WorkspaceSymbol.project, action: openProject)
            Button(l("Im Finder zeigen", "Show in Finder"), systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
        }
        Divider()
        Button(l("Pfad kopieren", "Copy path"), systemImage: "doc.on.doc") { ProjectFolder.copy(project.path) }
    }

    /// The folder may have gone since the last check; then the row says so.
    private func openProject() {
        if RecentProject.isAvailable(folder) { open(project) } else { available = false }
    }
}
