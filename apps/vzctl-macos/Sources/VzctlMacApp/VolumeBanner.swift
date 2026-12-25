import SupervisorKit
import SwiftUI

/// Tells on every page that a volume with VMs or images is out of reach.
/// Dismissing holds until the shortage changes.
struct VolumeBanner: View {
    let monitor: HostMonitor
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @State private var dismissed: [StorageStatus.Shortage] = []

    var body: some View {
        let shortages = monitor.storage?.shortages ?? []
        if !shortages.isEmpty, shortages != dismissed {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.xmark").foregroundStyle(palette.warning)
                VStack(alignment: .leading, spacing: 4) { ForEach(shortages) { row($0) } }
                Spacer(minLength: 8)
                Button(l("Schließen", "Close"), systemImage: "xmark") { dismissed = shortages }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(palette.warning.opacity(0.13))
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace.volume-missing")
        }
    }

    private func row(_ shortage: StorageStatus.Shortage) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(shortage.place.problem?.text(l) ?? "").fontWeight(.medium)
            Text([shortage.place.remedy?.text(l), users(shortage)].compactMap { $0 }.joined(separator: " "))
                .font(.caption).foregroundStyle(palette.muted).lineLimit(2).textSelection(.enabled)
        }
    }

    private func users(_ shortage: StorageStatus.Shortage) -> String {
        let vms = shortage.vms.joined(separator: ", ")
        return shortage.vms.isEmpty ? l("Betroffen: Images", "Affected: images") : l("Betroffen: \(vms)", "Affected: \(vms)")
    }
}
