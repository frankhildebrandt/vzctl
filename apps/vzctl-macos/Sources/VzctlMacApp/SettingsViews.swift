import AppKit
import SupervisorKit
import SwiftUI

/// App-wide settings: appearance, shell, migration of old Tauri profiles,
/// updates, the host OIDC defaults and, when the supervisor is reachable, the
/// place of VM disks, MCP access tokens and the default Docker VM.
struct HostSettingsView: View {
    var client: SupervisorClient? = nil
    @Environment(NativePreferences.self) private var preferences
    @EnvironmentObject private var updates: AppUpdates
    @Environment(\.language) private var l
    var body: some View {
        @Bindable var settings = preferences
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Einstellungen", "Settings"), symbol: "gearshape",
                       detail: l("Gelten für alle Projekte auf diesem Mac.", "Apply to every project on this Mac."))
            Form {
                Section(l("Darstellung", "Appearance")) {
                    Picker(l("Sprache", "Language"), selection: $settings.language) {
                        Text(l("Systemstandard", "System default")).tag(NativeLanguage.system)
                        Text("Deutsch").tag(NativeLanguage.deDE)
                        Text("English").tag(NativeLanguage.enUS)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.language")
                    Picker(l("Farbschema", "Theme"), selection: $settings.theme) {
                        ForEach(NativeTheme.allCases, id: \.self) { Text($0.label(l)).tag($0) }
                    }
                    .accessibilityIdentifier("settings.theme")
                }
                ShellSettings()
                Section {
                    ProfileImportButton()
                } header: {
                    Text("Migration")
                } footer: {
                    Text(l("Die Tauri-App wird nicht mehr ausgeliefert. Der Import übernimmt nur ein altes Profil in diese App.",
                           "The Tauri app is no longer shipped. Import only moves an old profile into this app."))
                }
                if updates.isConfigured {
                    Section(l("Updates", "Updates")) {
                        Toggle(l("Automatisch nach Updates suchen", "Automatically check for updates"),
                               isOn: $updates.automaticallyChecksForUpdates)
                    }
                }
                if let client { StorageSettingsSection(client: client) }
                UplinkEditor(scope: .host)
                if let client {
                    MCPAccessSection(client: client)
                    DefaultDockerSettingsSection(client: client)
                }
            }
            .workspaceForm()
            .pageColumn()
        }
    }
}

struct UplinkEditor: View {
    let scope: UplinkScope
    var client: SupervisorClient? = nil
    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var snapshot: UplinkSnapshot?
    @State private var draft = Uplink()
    @State private var scopeInput = ""
    @State private var secret = ""
    @State private var issue: DiagnosticIssue?
    @State private var busy = true
    @State private var saved = false
    @State private var confirmRemoval = false

    private var isHost: Bool { scope == .host }
    private var provider: UplinkProvider { draft.type ?? .oidc }
    private var usesHostSecret: Bool { draft.clientSecretFile == nil || draft.clientSecretFile == "host" }
    private var operation: DiagnosticOperation { isHost ? .hostUplink : .stackUplink }

    private var loadedScopes: String {
        let defaults = (snapshot?.uplink?.type ?? .oidc).defaultScopes
        return (snapshot?.uplink?.scopes ?? (isHost ? defaults : [])).joined(separator: ", ")
    }

    private var unchanged: Bool {
        draft == (snapshot?.uplink ?? Uplink()) && scopeInput == loadedScopes && secret.isEmpty
    }

    private var showsSaved: Bool { saved && unchanged }

    private func field(_ path: WritableKeyPath<Uplink, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: path] ?? "" }, set: { draft[keyPath: path] = $0.isEmpty ? nil : $0 })
    }

    var body: some View {
        Section(isHost ? l("OIDC-Host-Defaults", "Host OIDC defaults") : l("OIDC im Projekt", "Project OIDC")) {
            if !isHost { Text(verbatim: "hypernetwork.config.yaml · spec.oidc.uplink").foregroundStyle(.secondary) }
            if snapshot != nil {
                if isHost {
                    Picker(l("Anbieter", "Provider"), selection: Binding(
                        get: { provider.rawValue },
                        set: { value in
                            if let next = UplinkProvider(rawValue: value) { selectProvider(next) }
                        }
                    )) {
                        ForEach(UplinkProvider.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    if let link = providerLink {
                        Button(l("App beim Anbieter registrieren", "Register an application with the provider"),
                               systemImage: "arrow.up.right.square") {
                            do { NSWorkspace.shared.open(try HostLinks.webURL(link)) }
                            catch { record(error) }
                        }
                    }
                }
                if !isHost || provider == .oidc { TextField("Issuer (HTTPS)", text: field(\.issuer)) }
                if isHost && provider == .microsoft { TextField("Tenant", text: field(\.tenant)) }
                TextField("Client ID", text: field(\.clientID))
                TextField("Scopes", text: $scopeInput)
                if !isHost {
                    Picker("UserInfo", selection: $draft.getUserInfo) {
                        Text(l("Host-Default", "Host default")).tag(nil as Bool?)
                        Text(l("Ein", "On")).tag(true as Bool?)
                        Text(l("Aus", "Off")).tag(false as Bool?)
                    }
                } else if provider == .oidc {
                    Toggle("UserInfo", isOn: Binding(get: { draft.getUserInfo ?? true }, set: { draft.getUserInfo = $0 }))
                }
                if !isHost {
                    Toggle(l("Host-Secret verwenden", "Use host secret"),
                           isOn: Binding(get: { usesHostSecret }, set: { draft.clientSecretFile = $0 ? "host" : "uplink-secret" }))
                }
                if isHost || !usesHostSecret {
                    SecureField(l("Neues Client-Secret", "New client secret"), text: $secret)
                }
                HStack {
                    Button(l("Speichern", "Save")) { Task { await save(remove: false) } }
                    if showsSaved {
                        Label(savedMessage, systemImage: "checkmark")
                            .accessibilityIdentifier("uplink.feedback")
                    }
                    if !isHost && snapshot?.uplink != nil {
                        Button(l("Overrides entfernen …", "Remove overrides…"), role: .destructive) { confirmRemoval = true }
                            .destructiveAction()
                    }
                }
                if (isHost || !usesHostSecret) && snapshot?.secretPresent == true {
                    Text(l("Secret vorhanden. Leer lassen, um es zu behalten.",
                           "Secret configured. Leave empty to keep it.")).foregroundStyle(.secondary)
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if let issue {
                IssueNotice(issue: issue)
                Button(l("Neu laden", "Reload")) { Task { await load() } }
            }
        }
        .disabled(busy)
        .task(id: scope) { await load() }
        .polling(id: scope) { await follow() }
        .alert(l("Projekt-Overrides entfernen?", "Remove project overrides?"), isPresented: $confirmRemoval) {
            Button(l("Entfernen", "Remove"), role: .destructive) { Task { await save(remove: true) } }
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
        }
    }

    private var savedMessage: String {
        if isHost { return l("Host-Vorgaben gespeichert", "Host defaults saved") }
        if snapshot?.uplink == nil { return l("Projekt-Overrides entfernt", "Project overrides removed") }
        return l("Projekt-Overrides gespeichert", "Project overrides saved")
    }

    private var providerLink: String? {
        switch provider {
        case .github: "https://github.com/settings/developers"
        case .discord: "https://discord.com/developers/applications"
        case .microsoft: "https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade"
        case .oidc: nil
        }
    }

    private func selectProvider(_ next: UplinkProvider) {
        draft.type = next
        draft.issuer = nil
        draft.tenant = next == .microsoft ? "common" : nil
        scopeInput = next.defaultScopes.joined(separator: ", ")
        draft.getUserInfo = next == .oidc ? true : nil
    }

    private func record(_ error: any Error) {
        let problem = DiagnosticIssue(error)
        issue = problem
        if problem.reason != "noOIDC" { session.record(operation, problem) }
    }

    private func populate(_ result: UplinkSnapshot) {
        snapshot = result
        draft = result.uplink ?? Uplink()
        scopeInput = loadedScopes
        secret = ""
    }

    private func load() async {
        busy = true
        saved = false
        issue = nil
        defer { busy = false }
        do {
            let result = try await Task.detached { [scope] in try UplinkSettings.current.load(scope) }.value
            if !Task.isCancelled { populate(result) }
        } catch { if !Task.isCancelled { snapshot = nil; record(error) } }
    }

    /// Shows settings changed elsewhere, unless the form holds input of its own.
    private func follow() async {
        guard snapshot != nil, !busy, unchanged else { return }
        let latest = await Task.detached { [scope] in try? UplinkSettings.current.load(scope) }.value
        guard let latest, latest != snapshot, !busy, unchanged, !Task.isCancelled else { return }
        populate(latest)
    }

    private func save(remove: Bool) async {
        guard let snapshot, !busy else { return }
        busy = true
        saved = false
        issue = nil
        defer { busy = false }
        var value = draft
        value.clientID = value.clientID?.trimmingCharacters(in: .whitespaces)
        let scopes = scopeInput.split { $0 == "," || $0.isWhitespace }.map(String.init)
        value.scopes = scopes.isEmpty ? (isHost ? provider.defaultScopes : nil) : scopes
        if isHost { value.type = provider }
        if !isHost && !secret.isEmpty && !usesHostSecret { value.clientSecretFile = "uplink-secret" }
        do {
            let result = try await Task.detached { [value, secret, client] in
                try await UplinkSettings.current.save(remove ? nil : value, secret: secret, replacing: snapshot, client: client)
            }.value
            populate(result)
            saved = true
        } catch { record(error) }
    }
}
