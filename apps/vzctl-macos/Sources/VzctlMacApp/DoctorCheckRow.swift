import SupervisorKit
import SwiftUI

/// One row of the doctor checks panel: status icon, check id, message and the
/// details the supervisor reported. Its repair, if any, and copying live in
/// the context menu and the trailing ellipsis menu.
struct DoctorCheckRow: View {
    let check: DoctorReport.Check
    let fix: DoctorFix?
    let run: (HostAction) -> Void
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: DoctorStatus.symbol(check.status))
                .foregroundStyle(DoctorStatus.color(check.status, palette))
                .accessibilityLabel(check.status)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: check.id).font(.body.monospaced().weight(.semibold)).foregroundStyle(palette.ink)
                Text(verbatim: check.message).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(facts, id: \.name) { fact in
                    Text(verbatim: fact.name + ": " + fact.value)
                        .font(.caption.monospaced()).foregroundStyle(palette.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 8)
            if fix != nil {
                Menu { menuItems } label: { Image(systemName: "ellipsis") }
                    .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                    .help(l("Weitere Aktionen", "More actions"))
                    .accessibilityLabel(l("Weitere Aktionen", "More actions"))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .contentShape(Rectangle())
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
    }

    /// Socket, port and certificate details, when the check reports them.
    private var facts: [(name: String, value: String)] {
        let details = check.details
        return [("Socket", details?.socket), (l("Gast-Port", "Guest port"), details?.guest_port.map(String.init)),
                (l("Zertifikat", "Certificate"), details?.cert), ("Fingerprint", details?.fingerprint)]
            .compactMap { name, value in value.map { (name, $0) } }
    }

    @ViewBuilder private var menuItems: some View {
        if let fix {
            Button(fix.label, systemImage: fix.symbol) { run(fix.action) }
            Divider()
        }
        Button(l("Meldung kopieren", "Copy message"), systemImage: "doc.on.doc") {
            ProjectFolder.copy(check.id + ": " + check.message)
        }
    }
}

/// Symbol and palette colour of a doctor status (`ok`, `warn`, `fail`).
enum DoctorStatus {
    static func symbol(_ status: String) -> String {
        switch status {
        case "ok": "checkmark.circle.fill"
        case "warn": "exclamationmark.triangle.fill"
        case "fail": "xmark.octagon.fill"
        default: "questionmark.circle"
        }
    }

    static func color(_ status: String, _ palette: WorkspacePalette) -> Color {
        switch status {
        case "ok": palette.positive
        case "warn": palette.warning
        case "fail": palette.danger
        default: palette.muted
        }
    }
}
