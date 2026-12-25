import AppKit
import SupervisorKit
import SwiftUI

struct VMLogView: View {
    let model: ProjectWindowModel
    let vm: ProjectVM?
    let l: (String, String) -> String

    var body: some View {
        LoadStatus(state: model.logState)
        if let source = model.selectedSource {
            LogBrowser(model: model, source: source, l: l)
                .id(source)
        } else if model.detailState == .ready {
            Group {
                if let vm, !vm.present {
                    ContentUnavailableView(l("VM ist noch nicht angelegt", "VM has not been created"), systemImage: "desktopcomputer")
                } else if vm?.state == "stopped" {
                    ContentUnavailableView(l("VM ist gestoppt", "VM is stopped"), systemImage: "pause.circle",
                                           description: Text(l("Die letzte Bootausgabe steht unter „Serielles Log“.",
                                                               "The last boot output is under “Serial log”.")))
                } else {
                    ContentUnavailableView(l("Keine Logquelle verfügbar", "No log source available"), systemImage: "text.alignleft")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Holds the filter and does not read the lines itself: at 20 lines a second,
/// rebuilding the filter bar for each of them keeps the main thread busy.
private struct LogBrowser: View {
    let model: ProjectWindowModel
    let source: String
    let l: (String, String) -> String
    @State private var filter = GuestLogFilter()
    @AppStorage("logs.showTime") private var showTime = true

    var body: some View {
        filterBar
        LoadStatus(state: model.historyState)
        LogLineList(model: model, source: source, filter: filter, showTime: showTime, l: l)
    }

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            filterControls { sourcePicker.fixedSize() }
            filterControls { sourcePicker.frame(minWidth: 100, maxWidth: .infinity) }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var sourcePicker: some View {
        Picker(l("Quelle", "Source"), selection: Binding(get: { source }, set: { model.selectSource($0) })) {
            ForEach(model.sources) { item in Text(item.name).tag(item.name) }
        }
        .labelsHidden()
        .help(l("Logquelle", "Log source"))
        .accessibilityIdentifier("logs.source")
    }

    private func filterControls(@ViewBuilder source: () -> some View) -> some View {
        HStack(spacing: 8) {
            source()
            WorkspaceSearchField(prompt: l("Text filtern", "Filter text"), text: $filter.text, identifier: "logs.filter")
                .frame(minWidth: 120, idealWidth: 180)
                .help(l("Suchbegriffe mit | trennen", "Separate search terms with |"))
            Picker(l("Mindeststufe", "Minimum level"), selection: $filter.minimumLevel) {
                ForEach(GuestLogLevel.allCases, id: \.self) { level in
                    Text(level == .all ? l("Alle Stufen", "All levels") : level.name).tag(level)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help(l("Mindeststufe", "Minimum level"))
            .accessibilityIdentifier("logs.level")
            Toggle(l("Zeit", "Time"), systemImage: "clock", isOn: $showTime)
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(l("Zeitstempel vor jeder Zeile anzeigen", "Show a timestamp before each line"))
                .accessibilityIdentifier("logs.time")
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
