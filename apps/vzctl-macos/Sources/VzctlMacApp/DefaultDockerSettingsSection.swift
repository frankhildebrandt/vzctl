import SupervisorKit
import SwiftUI

/// Host settings of the default Docker VM. Saving writes only the changed
/// fields through the supervisor; the CLI validates them.
struct DefaultDockerSettingsSection: View {
    @Environment(\.language) private var l
    let client: SupervisorClient
    @State private var loaded: DefaultDockerSettings?
    @State private var draft: DefaultDockerSettings?
    @State private var error: NativeMessage?
    @State private var busy = true
    @State private var saved = false

    var body: some View {
        Section {
            if let binding = Binding($draft) { fields(binding) }
            if busy { ProgressView().controlSize(.small) }
            ResourceMessage(error: error)
            if loaded == nil, !busy { Button(l("Neu laden", "Reload")) { Task { await load() } } }
        } header: {
            Text(l("Default-Docker-VM", "Default Docker VM"))
        } footer: {
            Text(l("Größen: „auto“ lernt aus der Nutzung, sonst fest (4, 8GiB, 80G). Dauern wie 30m oder 24h; Idle-Stop 0 = aus.",
                   "Sizes: “auto” learns from use, else fixed (4, 8GiB, 80G). Durations like 30m or 24h; idle-stop 0 = off."))
        }
        .disabled(busy)
        .task { await load() }
        .polling(every: .seconds(10)) { await follow() }
    }

    @ViewBuilder private func fields(_ draft: Binding<DefaultDockerSettings>) -> some View {
        Toggle(l("Aktiviert", "Enabled"), isOn: draft.enabled).accessibilityIdentifier("settings.default-docker.enabled")
        TextField("Image", text: draft.image)
        TextField("CPUs", text: draft.cpus)
        TextField(l("Arbeitsspeicher", "Memory"), text: draft.memory)
        TextField(l("Disk", "Disk"), text: draft.disk)
        bounds(l("Autosizing CPUs", "Autosize CPUs"), draft.autosize.cpus)
        bounds(l("Autosizing Speicher", "Autosize memory"), draft.autosize.memory)
        bounds(l("Autosizing Disk", "Autosize disk"), draft.autosize.disk)
        TextField(l("Stopp bei Inaktivität", "Idle stop"), text: draft.idleStop)
        TextField(l("Aufräumen alle", "Prune every"), text: draft.prune.every)
        TextField(l("Gestoppte Container nach", "Stopped containers after"), text: draft.prune.stoppedContainersAfter)
        TextField(l("Build-Cache nach", "Build cache after"), text: draft.prune.buildCacheAfter)
        Picker("Trim", selection: draft.trim) {
            Text(l("Nach dem Aufräumen", "After pruning")).tag("afterPrune")
            Text(l("Nie", "Never")).tag("never")
        }
        HStack {
            Button(l("Speichern", "Save")) { Task { await save() } }
                .disabled(draft.wrappedValue == loaded)
                .accessibilityIdentifier("settings.default-docker.save")
            if saved, draft.wrappedValue == loaded {
                Label(l("Gespeichert", "Saved"), systemImage: "checkmark")
            }
        }
    }

    private func bounds(_ title: String, _ value: Binding<DefaultDockerSettings.Bounds>) -> some View {
        LabeledContent(title) {
            HStack {
                TextField("min", text: value.min).labelsHidden()
                Text(verbatim: "–")
                TextField("max", text: value.max).labelsHidden()
            }
        }
    }

    private func load() async {
        busy = true
        saved = false
        defer { busy = false }
        do {
            let settings = try await client.defaultDockerSettings()
            loaded = settings
            draft = settings
            error = nil
        } catch { if !Task.isCancelled { self.error = NativeMessage(error) } }
    }

    /// Shows settings changed elsewhere, unless the form holds input of its own.
    private func follow() async {
        guard loaded != nil, !busy, draft == loaded,
              let latest = try? await client.defaultDockerSettings(),
              !busy, draft == loaded, !Task.isCancelled, latest != loaded else { return }
        loaded = latest
        draft = latest
    }

    private func save() async {
        guard let draft, let loaded else { return }
        busy = true
        defer { busy = false }
        do {
            let settings = try await client.saveDefaultDockerSettings(draft, from: loaded)
            self.loaded = settings
            self.draft = settings
            error = nil
            saved = true
        } catch { self.error = NativeMessage(error) }
    }
}
