import SupervisorKit
import SwiftUI

/// Where VM disks and images live on this Mac: a default place and an
/// optional own place per stack. Every move asks first, because it stops VMs.
struct StorageSettingsSection: View {
    @Environment(\.language) private var l
    let client: SupervisorClient
    @State private var status: StorageStatus?
    @State private var target = ""
    @State private var migrate = true
    @State private var pending: PendingMove?
    @State private var job: SupervisorJob?
    @State private var busy = false
    @State private var error: NativeMessage?

    private struct PendingMove: Identifiable {
        let change: StorageChange
        let title, scope: String
        var id: String { title }
    }

    var body: some View {
        Section {
            if let status {
                defaultPlace(status)
                ForEach(status.stacks) { stackPlace($0, in: status) }
                ForEach(status.volumes) { volume($0) }
            }
            if busy { progress }
            ResourceMessage(error: error)
        } header: {
            Text(l("Speicherort der VMs", "VM storage"))
        } footer: {
            Text(l("Externe Datenträger brauchen APFS. Nur so teilen sich VMs ihr Basis-Image. Die Wahl gilt für diesen Mac.",
                   "External volumes need APFS, so that VMs can share their base image. The choice applies to this Mac."))
        }
        .disabled(busy)
        .task { await watch() }
        .sheet(item: $pending) { move in
            ConfirmationSheet(id: "settings.storage.confirm", title: move.title,
                              message: move.scope + " " + l(
                                "Laufende VMs werden dafür gestoppt und danach wieder gestartet. Trenne den Datenträger währenddessen nicht.",
                                "Running VMs are stopped for this and started again afterwards. Keep the volume connected."),
                              action: l("Umziehen", "Move")) { run(move.change) }
        }
    }

    // MARK: Rows

    @ViewBuilder private func defaultPlace(_ status: StorageStatus) -> some View {
        Picker(l("Standard", "Default"), selection: $target) { places(status, selected: target) }
            .accessibilityIdentifier("settings.storage.default")
        Toggle(l("Vorhandene VMs und Images mit umziehen", "Move existing VMs and images too"), isOn: $migrate)
            .accessibilityIdentifier("settings.storage.migrate")
        Button(migrate ? l("Umziehen …", "Move…") : l("Speichern", "Save")) { applyDefault(status) }
            .disabled(!migrate && target == status.default.location)
            .accessibilityIdentifier("settings.storage.apply")
    }

    private func stackPlace(_ stack: StorageStatus.Stack, in status: StorageStatus) -> some View {
        Picker(selection: Binding(get: { stack.choice }, set: { confirm(stack, to: $0, in: status) })) {
            Text(l("Wie Standard", "Same as default")).tag("default")
            places(status, selected: stack.choice)
        } label: {
            Text(stack.name)
            ForEach(Set(stack.vms.compactMap(\.storage)).sorted { $0.name < $1.name }, id: \.self) { place in
                Text(place.problem?.text(l) ?? l("Liegt auf: \(name(place.location, status))", "Stored on: \(name(place.location, status))"))
            }
        }
        .accessibilityIdentifier("settings.storage.stack." + stack.name)
    }

    /// Usable volumes, plus the current choice while its volume is away.
    @ViewBuilder private func places(_ status: StorageStatus, selected: String) -> some View {
        Text(l("Dieser Mac", "This Mac")).tag("internal")
        ForEach(status.volumes.filter { $0.uuid != nil && ($0.usable || $0.uuid == selected) }) { volume in
            Text(volume.name).tag(volume.uuid ?? "")
        }
    }

    private func volume(_ volume: StorageStatus.Volume) -> some View {
        LabeledContent {
            if let free = volume.free_bytes, volume.usable {
                Text(l("\(free.formatted(.byteCount(style: .file))) frei", "\(free.formatted(.byteCount(style: .file))) free"))
            } else {
                Text(obstacle(volume))
            }
        } label: {
            Label(volume.name, systemImage: volume.usable ? "externaldrive" : "externaldrive.badge.xmark")
        }
    }

    private func obstacle(_ volume: StorageStatus.Volume) -> String {
        if volume.state == .missing { return l("Nicht angeschlossen", "Not connected") }
        if let filesystem = volume.filesystem, filesystem != "apfs" { return l("Kein APFS", "Not APFS") }
        return volume.problem ?? ""
    }

    @ViewBuilder private var progress: some View {
        if let progress = job?.progress {
            ProgressView(value: Double(progress.percent), total: 100) {
                Text(progress.label ?? l("Umzug läuft …", "Moving…"))
            }
        } else {
            ProgressView(l("Umzug läuft …", "Moving…")).controlSize(.small)
        }
    }

    // MARK: Changes

    private func name(_ location: String, _ status: StorageStatus) -> String {
        if location == "internal" { return l("Dieser Mac", "This Mac") }
        return status.volumes.first { $0.uuid == location }?.name ?? location
    }

    private func applyDefault(_ status: StorageStatus) {
        let change = StorageChange.setDefault(volume: target, migrate: migrate)
        guard migrate else { return run(change) }
        let place = name(target, status)
        pending = PendingMove(change: change, title: l("Alles nach „\(place)“ umziehen?", "Move everything to “\(place)”?"),
                              scope: l("Images und alle VMs ohne eigenen Speicherort ziehen um.",
                                       "Images and all VMs without a place of their own are moved."))
    }

    private func confirm(_ stack: StorageStatus.Stack, to choice: String, in status: StorageStatus) {
        guard choice != stack.choice else { return }
        let place = name(choice == "default" ? status.default.location : choice, status)
        pending = PendingMove(change: .moveStack(stack.name, volume: choice),
                              title: l("„\(stack.name)“ nach „\(place)“ umziehen?", "Move “\(stack.name)” to “\(place)”?"),
                              scope: l("Alle VMs des Stacks ziehen um.", "All VMs of the stack are moved."))
    }

    private func run(_ change: StorageChange) {
        busy = true
        Task {
            do { await follow(try await client.startStorageChange(change)) } catch { finish(error) }
        }
    }

    // MARK: State

    /// Follows volumes as they come and go. A running move is picked up again.
    private func watch() async {
        if let running = try? await client.runningStorageJob() { Task { await follow(running) } }
        let events = client.subscribeEvents { $0.type == .storageStatus }
        defer { events.cancel() }
        while !Task.isCancelled {
            if !busy { await load() }
            await events.waitForRefresh(upTo: .seconds(10))
        }
    }

    private func follow(_ id: String) async {
        busy = true
        do {
            try await client.followStorageJob(id) { current in await MainActor.run { job = current } }
            finish(nil)
        } catch { finish(error) }
        await load()
    }

    private func finish(_ failure: (any Error)?) {
        busy = false
        job = nil
        error = failure.map { NativeMessage($0) }
    }

    /// Keeps an unsaved choice of the default place.
    private func load() async {
        do {
            let latest = try await client.storageStatus()
            if status == nil || target == status?.default.location { target = latest.default.location }
            status = latest
        } catch { if !Task.isCancelled, status == nil { self.error = NativeMessage(error) } }
    }
}
