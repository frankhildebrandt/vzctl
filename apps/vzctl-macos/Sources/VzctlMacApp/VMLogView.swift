import AppKit
import SupervisorKit
import SwiftUI

struct VMLogView: View {
    let model: ProjectWindowModel
    let vm: ProjectVM?
    let l: (String, String) -> String

    var body: some View {
        HStack(spacing: 12) {
            Text(l("Live-Logs", "Live logs")).font(.headline)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(model.sources) { source in
                        Button(source.name) { model.selectSource(source.name) }
                            .buttonStyle(.bordered)
                            .tint(model.selectedSource == source.name ? .accentColor : nil)
                            .accessibilityAddTraits(model.selectedSource == source.name ? .isSelected : [])
                            .accessibilityIdentifier("workspace.source." + source.name)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        LoadStatus(state: model.logState)
        if let source = model.selectedSource {
            LogBrowser(model: model, source: source, l: l)
                .id(source)
        } else if model.detailState == .ready {
            if let vm, !vm.present {
                ContentUnavailableView(l("VM ist noch nicht angelegt", "VM has not been created"), systemImage: "desktopcomputer")
            } else if vm?.state == "stopped" {
                ContentUnavailableView(l("VM ist gestoppt", "VM is stopped"), systemImage: "pause.circle")
            } else {
                ContentUnavailableView(l("Keine Logquelle verfügbar", "No log source available"), systemImage: "text.alignleft")
            }
        }
    }
}

private struct LogBrowser: View {
    let model: ProjectWindowModel
    let source: String
    let l: (String, String) -> String
    @State private var filter = GuestLogFilter()
    @State private var detail: GuestLogLine?

    var body: some View {
        HStack {
            TextField(l("Text filtern", "Filter text"), text: $filter.text)
                .textFieldStyle(.roundedBorder)
                .help(l("Suchbegriffe mit | trennen", "Separate search terms with |"))
                .accessibilityIdentifier("logs.filter")
            Picker(l("Mindeststufe", "Minimum level"), selection: $filter.minimumLevel) {
                ForEach(GuestLogLevel.allCases, id: \.self) { level in
                    Text(level == .all ? l("Alle", "All") : level.name).tag(level)
                }
            }
            .fixedSize()
            .accessibilityIdentifier("logs.level")
        }
        .padding(.horizontal, 20)
        HStack {
            if model.supportsLogHistory {
                Button(l("Ältere Zeilen laden", "Load older lines"), action: model.loadOlder)
                    .disabled(!model.canLoadOlder)
                    .accessibilityIdentifier("logs.older")
            }
            if model.history != nil {
                Button(l("Zurück zu Live", "Back to live"), action: model.returnToLive)
                    .accessibilityIdentifier("logs.live")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 5)
        LoadStatus(state: model.historyState)

        let rows = filter.apply(to: model.displayedLines)
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(rows) { line in
                        Button { detail = line } label: {
                            Text(verbatim: line.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(line.text)
                        .accessibilityHint(l("Zeilendetails öffnen", "Open line details"))
                    }
                }
                .font(.system(.body, design: .monospaced))
                .padding(.horizontal, 20)
            }
            .defaultScrollAnchor(model.history == nil ? .bottom : .top)
            .onChange(of: rows.last?.id) { _, last in
                if model.history == nil, let last { reader.scrollTo(last, anchor: .bottom) }
            }
            .onChange(of: model.history?.first?.id) { _, cursor in
                if cursor != nil, let first = rows.first { reader.scrollTo(first.id, anchor: .top) }
            }
            .overlay {
                if rows.isEmpty && model.logState == .ready {
                    let empty = model.displayedLines.isEmpty
                    Text(empty ? l("Keine Logzeilen", "No log lines") : l("Keine passenden Zeilen", "No matching lines"))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("workspace.log")
        }
        .sheet(item: $detail) { line in
            LogLineDetail(line: line, source: source, l: l)
        }
    }
}

struct LogLineDetail: View {
    let line: GuestLogLine
    let source: String
    let l: (String, String) -> String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l("Zeilendetails", "Line details")).font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Grid(alignment: .leading, horizontalSpacing: 12) {
                        field(l("Logquelle", "Log source"), source)
                        if let origin = line.source, origin != source { field(l("Herkunft", "Origin"), origin) }
                        if let ts = line.ts { field(l("Zeit", "Time"), ts) }
                        if let level = line.level { field(l("Stufe", "Level"), level) }
                        if let session = line.session { field(l("Sitzung", "Session"), String(session)) }
                        if let index = line.index { field("Index", String(index)) }
                    }
                    Divider()
                    Text(verbatim: line.text)
                        .font(.body.monospaced())
                        .accessibilityIdentifier("logs.detail.text")
                    if !line.fields.isEmpty {
                        Divider()
                        Grid(alignment: .leading, horizontalSpacing: 12) {
                            ForEach(line.fields.keys.sorted(), id: \.self) { key in
                                field(key, line.fields[key] ?? "")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            HStack {
                Button(copied ? l("Kopiert", "Copied") : l("Text kopieren", "Copy text"), systemImage: "doc.on.doc") {
                    copied = copyText(to: .general)
                }
                .accessibilityIdentifier("logs.copy")
                ShareLink(item: line.text) { Label(l("Teilen", "Share"), systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("logs.share")
                Spacer()
                Button(l("Schließen", "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("logs.detail.close")
            }
        }
        .padding(20)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 260, idealHeight: 360)
    }

    func copyText(to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(line.text, forType: .string)
    }

    private func field(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: label).foregroundStyle(.secondary)
            Text(verbatim: value)
        }
    }
}
