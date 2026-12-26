import SupervisorKit
import SwiftUI

/// The sheet owns one preview. Only an explicit confirmation may send the
/// displayed plan. A late reply cannot revive a dismissed sheet.
@MainActor @Observable
final class StackConfirmation {
    private(set) var plan: StackPurgePlan?
    private(set) var error: NativeMessage?
    private var closed = false

    func load(_ request: StackRequest, model: ProjectOperations) async {
        guard request.action == .purge, !closed, plan == nil else { return }
        error = nil
        do {
            let snapshot = try await model.readPurgePlan()
            guard !closed, !Task.isCancelled else { return }
            plan = snapshot
        } catch {
            guard !closed, !Task.isCancelled else { return }
            self.error = NativeMessage(error)
        }
    }

    func cancel() {
        closed = true
        plan = nil
    }

    func allows(_ request: StackRequest, model: ProjectOperations) -> Bool {
        !closed && request.allowed(by: model) &&
            (request.action != .purge || plan?.permitsRemoval(of: request.project.id) == true)
    }

    func submit(_ request: StackRequest, model: ProjectOperations, force: Bool) -> Bool {
        guard allows(request, model: model) else { return false }
        model.submit(request.action, journalID: request.journal?.id, force: force, purgePlan: plan)
        cancel()
        return true
    }
}

struct StackPurgePreview: View {
    @Environment(\.language) private var l
    let plan: StackPurgePlan

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: plan.stackID).font(.headline)
                Spacer()
                Text(verbatim: "YAML " + plan.configRevision.prefix(12)).help(plan.configRevision)
                Text(verbatim: "Plan " + plan.planID.prefix(12)).help(plan.planID)
            }
            .font(.caption.monospaced())
            if !plan.executable {
                Label(l("Löschen gesperrt. Prüfe die ungeklärten Einträge und öffne die Vorschau erneut.",
                        "Removal blocked. Review unresolved items and reopen the preview."),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stack.purge.blocked")
            }
            List {
                group(.unresolved, l("Ungeklärt", "Unresolved"), "exclamationmark.triangle", .orange)
                group(.delete, l("Wird gelöscht", "Will be deleted"), "trash", .red)
                group(.keep, l("Bleibt erhalten", "Will be kept"), "checkmark.shield", .secondary)
            }
            .listStyle(.inset)
            .frame(height: 320)
            .accessibilityIdentifier("stack.purge.resources")
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private func group(_ decision: StackPurgePlan.Decision, _ title: String, _ symbol: String, _ color: Color) -> some View {
        let items = plan.actions.filter { $0.action == decision }
        if !items.isEmpty {
            Section {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.heading(l)).font(.body.bold())
                        Text(verbatim: item.details(l)).font(.callout.monospaced())
                        if let path = item.path { Text(verbatim: path).font(.callout.monospaced()) }
                        Text(verbatim: item.reason).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Label(title + " (\(items.count))", systemImage: symbol).foregroundStyle(color)
            }
        }
    }
}

extension StackPurgePlan.Item {
    func heading(_ l: NativeLanguage) -> String {
        let resource = switch kind {
        case "vm": "VM"
        case "disk": external == true ? l("Externe Festplatte", "External disk") : l("Lokale Festplatte", "Local disk")
        case "image": l("Basisimage (schreibgeschützt)", "Base image (read-only)")
        case "volume": l("Host-Volume", "Host volume")
        case "network": l("Netz", "Network")
        case "attachment": l("Netzanschluss", "Network adapter")
        case "port": l("Portweiterleitung", "Port forward")
        default: kind
        }
        return resource + " · " + name
    }

    func details(_ l: NativeLanguage) -> String {
        var fields = [l("Besitzer", "Owner") + " " + owner]
        if let vm_id, vm_id != name { fields.append(vm_id) }
        if let instance_id { fields.append(l("Instanz", "Instance") + " " + instance_id) }
        fields.append(contentsOf: [host, state, cidr].compactMap { $0 })
        return fields.joined(separator: " · ")
    }
}
