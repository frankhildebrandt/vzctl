import SupervisorKit
import SwiftUI

struct DoctorView: View {
    let client: SupervisorClient
    let project: SupervisorProject?
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @Environment(SessionDiagnostics.self) private var session
    @State private var report: DoctorReport?
    @State private var issue: DiagnosticIssue?
    @State private var busy = false
    @State private var completed = false
    @State private var confirmRemoval = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Label("Doctor", systemImage: "stethoscope").font(.title2.bold())
                    Spacer()
                    Button(l("Erneut prüfen", "Run checks")) { Task { await refresh() } }
                    if let report { CopyReport(report: report.report) }
                }
                if let report { verdict(report) }
                if let report { Text(report.report) }
                if busy { ProgressView().controlSize(.small) }
                if let issue { IssueNotice(issue: issue) }
                if completed { Label(l("Aktion ausgeführt", "Action completed"), systemImage: "checkmark") }
            }
            if let project {
                Section("DNS · " + project.name) {
                    action(l("Resolver installieren", "Install resolver"), .resolver(install: true, projectFolder: URL(fileURLWithPath: project.path)))
                    Button(l("Resolver entfernen …", "Remove resolver…"), role: .destructive) { confirmRemoval = true }.destructiveAction()
                }
            }
            if let report {
                ForEach(sorted(report.checks), id: \.id) { check in
                    Section {
                        LabeledContent(check.status) { Text(check.message).textSelection(.enabled) }
                        if let socket = check.details?.socket { LabeledContent("Socket", value: socket).textSelection(.enabled) }
                        if let port = check.details?.guest_port { LabeledContent(l("Gast-Port", "Guest port"), value: String(port)) }
                        if let cert = check.details?.cert { LabeledContent(l("Zertifikat", "Certificate"), value: cert).textSelection(.enabled) }
                        if let fp = check.details?.fingerprint { LabeledContent("Fingerprint", value: fp).textSelection(.enabled) }
                        if check.id == "dns.bind_helper", check.details?.requires_helper == true, check.status != "ok" {
                            action(l("Bind-Helper installieren", "Install bind helper"), .installBindHelper)
                                .accessibilityIdentifier("doctor.bind")
                        }
                        if check.id == "certs.host_trust" {
                            if check.details?.present == false {
                                action(l("CA anlegen", "Initialize CA"), .initializeCA)
                            } else if check.details?.present == true && check.details?.trusted == false {
                                action(l("CA vertrauen", "Trust CA"), .trustCA)
                            }
                        }
                        if check.id == "supervisor.health", check.details?.vz_edge_ok == false,
                           check.details?.remediation?.edge?.action == "restart" {
                            action(l("vz-edge neu starten", "Restart vz-edge"), .restartEdge)
                        }
                    } header: {
                        Label { Text(check.id) } icon: {
                            Image(systemName: symbol(check.status)).foregroundStyle(color(check.status))
                        }
                    }
                }
            }
        }
        .formStyle(.grouped).disabled(busy)
        .task { await refresh() }
        .alert(l("Projekt-Resolver entfernen?", "Remove project resolver?"), isPresented: $confirmRemoval) {
            Button(l("Entfernen", "Remove"), role: .destructive) {
                if let project { Task { await run(.resolver(install: false, projectFolder: URL(fileURLWithPath: project.path))) } }
            }
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
        }
    }

    private func verdict(_ report: DoctorReport) -> some View {
        let open = report.checks.filter { $0.status != "ok" }
        let failed = open.contains { $0.status == "fail" }
        return Label(open.isEmpty ? l("Alles in Ordnung", "Everything is fine")
                        : open.count == 1 ? l("1 Punkt braucht Aufmerksamkeit", "1 item needs attention")
                        : l("\(open.count) Punkte brauchen Aufmerksamkeit", "\(open.count) items need attention"),
                     systemImage: symbol(open.isEmpty ? "ok" : failed ? "fail" : "warn"))
            .font(.headline).foregroundStyle(color(open.isEmpty ? "ok" : failed ? "fail" : "warn"))
    }

    /// Whatever needs attention comes first.
    private func sorted(_ checks: [DoctorReport.Check]) -> [DoctorReport.Check] {
        ["fail", "warn"].flatMap { status in checks.filter { $0.status == status } }
            + checks.filter { $0.status != "fail" && $0.status != "warn" }
    }

    private func symbol(_ status: String) -> String {
        switch status {
        case "ok": "checkmark.circle.fill"
        case "warn": "exclamationmark.triangle.fill"
        case "fail": "xmark.octagon.fill"
        default: "questionmark.circle"
        }
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "ok": palette.positive
        case "warn": palette.warning
        case "fail": palette.danger
        default: palette.muted
        }
    }

    private func action(_ label: String, _ action: HostAction) -> some View {
        Button(label) { Task { await run(action) } }
    }

    private func capture(_ operation: DiagnosticOperation, _ error: any Error) {
        guard !Task.isCancelled else { return }
        let failure = DiagnosticIssue(error)
        issue = failure
        session.record(operation, failure)
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        issue = nil
        defer { busy = false }
        do { report = try await client.doctor() }
        catch { report = nil; capture(.doctor, error) }
    }

    private func run(_ action: HostAction) async {
        guard !busy else { return }
        busy = true
        issue = nil
        completed = false
        do {
            try await client.perform(action)
            completed = true
            busy = false
            await refresh()
        } catch { busy = false; capture(action.operation, error) }
    }
}
