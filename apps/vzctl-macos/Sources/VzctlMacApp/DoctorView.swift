import SupervisorKit
import SwiftUI

/// Host checks of the supervisor. Checks that need attention come first in one
/// list panel; re-run, copy, available repairs and the project resolver sit in
/// the window's title bar.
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
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: "Doctor", symbol: "stethoscope", detail: summary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let issue { IssueNotice(issue: issue).foregroundStyle(palette.danger) }
                    if completed {
                        Label(l("Aktion ausgeführt", "Action completed"), systemImage: "checkmark").foregroundStyle(palette.positive)
                    }
                    if let report { checks(report) }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
                .pageColumn()
            }
        }
        .toolbar { pageActions }
        .polling(every: .seconds(20)) { await refresh(quietly: report != nil) }
        .alert(l("Projekt-Resolver entfernen?", "Remove project resolver?"), isPresented: $confirmRemoval) {
            Button(l("Entfernen", "Remove"), role: .destructive) {
                if let project { Task { await run(.resolver(install: false, projectFolder: URL(fileURLWithPath: project.path))) } }
            }
            Button(l("Abbrechen", "Cancel"), role: .cancel) {}
        }
    }

    private func checks(_ report: DoctorReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(spacing: 0) {
                ForEach(Array(sorted(report.checks).enumerated()), id: \.element.id) { index, check in
                    if index > 0 { Divider() }
                    DoctorCheckRow(check: check, fix: DoctorFix.fix(for: check, l)) { action in Task { await run(action) } }
                }
            }
            .disabled(busy)
            .workspacePanel(padding: 0)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("doctor.checks")
            Text(verbatim: report.report).font(.caption.monospaced()).foregroundStyle(palette.muted).textSelection(.enabled)
        }
    }

    /// Verdict and number of checks for the page header.
    private var summary: String? {
        guard let report else { return busy ? l("Prüfe …", "Checking…") : nil }
        let open = report.checks.count { $0.status != "ok" }
        let verdict = open == 0 ? l("Alles in Ordnung", "Everything is fine")
            : open == 1 ? l("1 Punkt braucht Aufmerksamkeit", "1 item needs attention")
            : l("\(open) Punkte brauchen Aufmerksamkeit", "\(open) items need attention")
        return verdict + " · " + l("\(report.checks.count) Prüfungen", "\(report.checks.count) checks")
    }

    /// Whatever needs attention comes first.
    private func sorted(_ checks: [DoctorReport.Check]) -> [DoctorReport.Check] {
        ["fail", "warn"].flatMap { status in checks.filter { $0.status == status } }
            + checks.filter { $0.status != "fail" && $0.status != "warn" }
    }

    /// Re-run and copy, then one button per available repair, then the
    /// resolver of the selected project.
    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            if busy { ProgressView().controlSize(.small) }
            Button(l("Erneut prüfen", "Run checks"), systemImage: "arrow.clockwise") { completed = false; Task { await refresh() } }
                .disabled(busy).help(l("Alle Prüfungen erneut ausführen", "Run all checks again"))
                .accessibilityIdentifier("doctor.refresh")
            if let report { CopyReport(report: report.report).help(l("Diagnose kopieren", "Copy diagnostics")) }
        }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            ForEach(report?.checks.compactMap { DoctorFix.fix(for: $0, l) } ?? []) { fix in
                Button(fix.label, systemImage: fix.symbol) { Task { await run(fix.action) } }
                    .disabled(busy).help(fix.label)
                    .accessibilityIdentifier(fix.id)
            }
            if let project { resolverMenu(project) }
        }
    }

    private func resolverMenu(_ project: SupervisorProject) -> some View {
        let folder = URL(fileURLWithPath: project.path)
        return Menu(l("DNS-Resolver", "DNS resolver"), systemImage: "network") {
            Button(l("Resolver installieren", "Install resolver"), systemImage: "plus.circle") {
                Task { await run(.resolver(install: true, projectFolder: folder)) }
            }
            .accessibilityIdentifier("doctor.resolver.install")
            Button(l("Resolver entfernen …", "Remove resolver…"), systemImage: "trash", role: .destructive) { confirmRemoval = true }
                .accessibilityIdentifier("doctor.resolver.remove")
        }
        .disabled(busy)
        .help(l("/etc/resolver für \(project.name)", "/etc/resolver for \(project.name)"))
        .accessibilityIdentifier("doctor.resolver")
    }

    private func capture(_ operation: DiagnosticOperation, _ error: any Error) {
        guard !Task.isCancelled else { return }
        let failure = DiagnosticIssue(error)
        issue = failure
        session.record(operation, failure)
    }

    /// `quietly` keeps the shown report and its buttons until the next one arrives.
    private func refresh(quietly: Bool = false) async {
        guard !busy else { return }
        if !quietly { busy = true; issue = nil }
        defer { if !quietly { busy = false } }
        do {
            let latest = try await client.doctor()
            guard !Task.isCancelled, !quietly || !busy else { return }
            report = latest
        } catch where !quietly { report = nil; capture(.doctor, error) } catch {}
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
