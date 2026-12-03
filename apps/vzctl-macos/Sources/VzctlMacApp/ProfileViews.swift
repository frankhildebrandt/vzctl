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

struct RecentProjectsView: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(\.language) private var l
    let open: (RecentProject) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Zuletzt geöffnet", "Recent projects"), symbol: "clock",
                       detail: l("Auch Projekte, die der Supervisor gerade nicht kennt.", "Including projects the supervisor does not currently know.")) {
                ProfileImportButton()
            }
            if recent.projects.isEmpty {
                ContentUnavailableView(l("Keine zuletzt geöffneten Projekte", "No recent projects"), systemImage: "folder",
                                       description: Text(l("Öffne einen Ordner mit hypernetwork.config.yaml (⌘O).", "Open a folder with hypernetwork.config.yaml (⌘O).")))
                    .frame(maxHeight: .infinity)
            } else {
                List(recent.projects) { project in RecentProjectRow(project: project, open: open) }
                    .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct RecentProjectRow: View {
    @Environment(RecentProjects.self) private var recent
    @Environment(\.language) private var l
    @Environment(\.scenePhase) private var phase
    let project: RecentProject
    let open: (RecentProject) -> Void
    @State private var available: Bool?
    @State private var choosing = false
    @State private var invalidFolder = false

    private var folder: URL { URL(fileURLWithPath: project.path, isDirectory: true) }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: project.name).bold()
                Text(verbatim: project.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if available == false {
                    Label(l("Projektordner fehlt oder ist ungültig", "Project folder missing or invalid"),
                          systemImage: "folder.badge.questionmark")
                }
            }
            Spacer()
            if available == false {
                Button(l("Ordner zuordnen …", "Locate folder…")) { choosing = true }
                    .accessibilityIdentifier("recent.locate." + project.path)
            } else {
                Button(l("Öffnen", "Open")) {
                    if RecentProject.isAvailable(folder) { open(project) } else { available = false }
                }
                .disabled(available != true)
                .accessibilityIdentifier("recent.open." + project.path)
            }
        }
        .padding(.vertical, 4)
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
}
