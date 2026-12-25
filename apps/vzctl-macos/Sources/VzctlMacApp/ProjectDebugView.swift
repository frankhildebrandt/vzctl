import SupervisorKit
import SwiftUI

/// Queries against the debug sources (Postgres, MySQL, NATS) of one project.
/// Reload, debug doctor and copy sit in the title bar; the query is a form.
struct ProjectDebugView: View {
    let client: SupervisorClient
    let project: SupervisorProject
    let vms: [ProjectVM]
    let inventoryReady: Bool

    private var stopped: Bool {
        inventoryReady && !vms.isEmpty && vms.allSatisfy { !$0.present || $0.state == "stopped" }
    }

    private func viaVM(_ name: String?) -> ProjectVM? {
        guard inventoryReady, let name else { return nil }
        return vms.first { $0.id == name || $0.name == name }
    }

    private func isStopped(_ name: String?) -> Bool {
        guard let vm = viaVM(name) else { return false }
        return !vm.present || vm.state == "stopped"
    }

    @Environment(\.language) private var l
    @Environment(SessionDiagnostics.self) private var session
    @State private var sources: [String: DebugSource] = [:]
    @State private var kind = DebugKind.postgres
    @State private var source = ""
    @State private var sql = "SELECT 1"
    @State private var subject = ">"
    @State private var bucket = ""
    @State private var key = ""
    @State private var result: DebugResult?
    @State private var health: DebugHealth?
    @State private var issue: DiagnosticIssue?
    @State private var busy = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: l("Projekt-Debug", "Project debug"), symbol: "ladybug", detail: summary)
            Form {
                statusSection
                querySection
                if let result {
                    Section(l("Ergebnis", "Result")) {
                        Text(verbatim: result.display).font(.body.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .workspaceForm().disabled(busy)
            .pageColumn()
        }
        .toolbar { pageActions }
        .onChange(of: source) { result = nil }
        .task(id: project.id) {
            await loadSources()
            if !sources.isEmpty && sources.values.allSatisfy({ viaVM($0.via)?.state == "running" }) && !Task.isCancelled {
                await check()
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await followSources()
            }
        }
    }

    /// State of the stack and its sources for the page header.
    private var summary: String {
        if stopped { return l("Stack gestoppt", "Stack stopped") }
        if health?.ok == true { return l("Quellen bereit", "Sources ready") }
        return l("Datenbanken und NATS von \(project.name) abfragen", "Query databases and NATS of \(project.name)")
    }

    /// Debug doctor results and load errors; hidden while there are none.
    @ViewBuilder private var statusSection: some View {
        let checks = stopped ? [] : health?.checks ?? []
        if issue != nil || !checks.isEmpty || (health?.ok == false && !stopped) {
            Section("Status") {
                if let issue { IssueNotice(issue: issue) }
                ForEach(Array(checks.enumerated()), id: \.offset) { _, check in
                    let vm = check.vmId ?? check.via
                    if isStopped(vm) {
                        Label([vm, l("VM gestoppt", "VM stopped")].compactMap { $0 }.joined(separator: " · "),
                              systemImage: "pause.circle")
                    } else {
                        Text([check.tool ?? check.type, vm, check.status, check.message].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                if health?.ok == false && checks.isEmpty && !stopped { Text(l("Quellen prüfen", "Check sources")) }
            }
        }
    }

    @ViewBuilder private var querySection: some View {
        if !sources.isEmpty {
            Section(l("Abfrage", "Query")) {
                Picker(l("Typ", "Type"), selection: $kind) {
                    ForEach(DebugKind.allCases.filter { sources[$0.rawValue] != nil }, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: kind) { selectDefault() }
                Picker(l("Quelle", "Source"), selection: $source) {
                    ForEach(sources[kind.rawValue]?.entries ?? [], id: \.self) { Text($0).tag($0) }
                }
                if let via = sources[kind.rawValue]?.via {
                    LabeledContent("Via", value: via)
                    if !stopped && isStopped(via) { Label(l("VM gestoppt", "VM stopped"), systemImage: "pause.circle") }
                }
                if kind == .nats { natsFields } else { sqlFields }
            }
        } else if !busy && issue == nil {
            Text(l("Keine Debugquellen konfiguriert.", "No debug sources configured."))
        }
    }

    @ViewBuilder private var natsFields: some View {
        queryButton(l("Streams anzeigen", "List streams"), .streams)
        TextField("Subject", text: $subject)
        queryButton(l("Nachrichten lesen", "Read messages"), .subscribe(subject)).disabled(subject.isEmpty)
        TextField("Bucket", text: $bucket)
        TextField(l("Schlüssel", "Key"), text: $key)
        queryButton(l("Wert lesen", "Read value"), .value(bucket: bucket, key: key)).disabled(bucket.isEmpty || key.isEmpty)
    }

    @ViewBuilder private var sqlFields: some View {
        TextField("SQL", text: $sql, axis: .vertical)
            .font(.body.monospaced()).lineLimit(2...8)
            .accessibilityIdentifier("debug.sql")
        queryButton(l("Abfrage ausführen", "Run query"), kind == .postgres ? .postgres(sql) : .mysql(sql))
            .disabled(sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("debug.run")
    }

    /// Reload, debug doctor and copying the last result.
    @ToolbarContentBuilder private var pageActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            if busy { ProgressView().controlSize(.small) }
            Button(l("Quellen laden", "Reload sources"), systemImage: "arrow.clockwise") { Task { await loadSources() } }
                .disabled(busy).help(l("Debugquellen neu laden", "Reload the debug sources"))
                .accessibilityIdentifier("debug.reload")
            Button(l("Debug-Diagnose", "Debug Doctor"), systemImage: "stethoscope") { Task { await check() } }
                .disabled(busy || stopped)
                .help(l("Erreichbarkeit der Debugquellen prüfen", "Check that the debug sources are reachable"))
                .accessibilityIdentifier("debug.doctor")
            if let result { CopyReport(report: result.report).help(l("Ergebnis kopieren", "Copy result")) }
        }
    }

    private func selectDefault() {
        let options = sources[kind.rawValue]
        source = options?.entries.first(where: { $0 == options?.default }) ?? options?.entries.first ?? ""
        result = nil
    }

    private func loadSources() async {
        busy = true
        issue = nil
        defer { busy = false }
        do {
            sources = try await client.debugSources(project.id)
            if sources[kind.rawValue] == nil { kind = DebugKind.allCases.first { sources[$0.rawValue] != nil } ?? .postgres }
            selectDefault()
        } catch { sources = [:]; record(error, .debugSources) }
    }

    /// Takes over sources changed elsewhere; a selection that still exists stays.
    private func followSources() async {
        guard !busy, let latest = try? await client.debugSources(project.id), !busy, latest != sources else { return }
        sources = latest
        if latest[kind.rawValue]?.entries.contains(source) != true { selectDefault() }
    }

    private func check() async {
        busy = true
        issue = nil
        defer { busy = false }
        do { health = try await client.debugHealth(project.id) }
        catch { health = nil; record(error, .debugDoctor) }
    }

    private func queryButton(_ title: String, _ query: DebugQuery) -> some View {
        Button(title) {
            Task {
                guard !busy else { return }
                busy = true
                issue = nil
                result = nil
                defer { busy = false }
                do { result = try await client.query(query, stack: project.id, source: source) }
                catch { record(error, query.operation) }
            }
        }
        .disabled(source.isEmpty || stopped || isStopped(sources[kind.rawValue]?.via))
    }

    private func record(_ error: any Error, _ operation: DiagnosticOperation) {
        guard !Task.isCancelled else { return }
        let failure = DiagnosticIssue(error)
        issue = failure
        session.record(operation, failure)
    }
}
