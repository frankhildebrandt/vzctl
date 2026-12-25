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

private struct LogBrowser: View {
    let model: ProjectWindowModel
    let source: String
    let l: (String, String) -> String
    @State private var filter = GuestLogFilter()
    @State private var detail: GuestLogLine?
    @State private var scrollingByHand = false
    @State private var position = ScrollPosition(idType: GuestLogLine.ID.self)
    @State private var viewport = CGRect.zero
    @AppStorage("logs.showTime") private var showTime = true

    var body: some View {
        filterBar
        LoadStatus(state: model.historyState)

        let rows = filter.apply(to: model.displayedLines)
        let columns = LogColumns(lines: rows, wantsTime: showTime)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { line in
                    Button { detail = line } label: { LogRow(line: line, columns: columns) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(line.text)
                        .accessibilityValue(line.severity.rawValue >= GuestLogLevel.warn.rawValue ? line.severity.name : "")
                        .accessibilityHint(l("Zeilendetails öffnen", "Open line details"))
                        .contextMenu {
                            Button(l("Zeile kopieren", "Copy line"), systemImage: "doc.on.doc") { ProjectFolder.copy(line.text) }
                        }
                        .onKeyPress(.pageUp, action: pageUp)
                }
            }
            .scrollTargetLayout()
            .font(.callout.monospaced())
            .padding(.vertical, 6)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.topLeading, for: .alignment)
        .defaultScrollAnchor(model.isFollowingLogs ? .bottom : nil, for: .sizeChanges)
        .scrollPosition($position)
        .focusable()
        .onKeyPress(.pageUp, action: pageUp)
        .onScrollPhaseChange { _, phase, context in
            let interacting = phase == .interacting || phase == .decelerating
            if (scrollingByHand || interacting) && Self.aboveEnd(context.geometry) {
                model.pauseLogFollowing()
            }
            scrollingByHand = interacting
        }
        .onScrollGeometryChange(for: CGRect.self, of: \.visibleRect) { _, rect in
            viewport = rect
        }
        .onScrollGeometryChange(for: Bool.self, of: Self.aboveEnd) { _, aboveEnd in
            if scrollingByHand && aboveEnd { model.pauseLogFollowing() }
        }
        .onKeyPress(keys: [.upArrow, .home]) { _ in
            model.pauseLogFollowing()
            return .ignored
        }
        .onChange(of: model.isFollowingLogs && !scrollingByHand ? rows.last?.id : nil) { _, last in
            if last != nil { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: model.history?.first?.id) { _, cursor in
            if cursor != nil, let first = rows.first { position.scrollTo(id: first.id, anchor: .top) }
        }
        .overlay {
            if rows.isEmpty && model.logState == .ready {
                let empty = model.displayedLines.isEmpty
                Text(empty ? l("Keine Logzeilen", "No log lines") : l("Keine passenden Zeilen", "No matching lines"))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("workspace.log")
        .overlay(alignment: .bottomTrailing) {
            if !model.isFollowingLogs { PendingLogButton(model: model, l: l).padding(12) }
        }
        .consoleSurface()
        .padding(.horizontal, 20).padding(.bottom, 16)
        .sheet(item: $detail) { line in
            LogLineDetail(line: line, source: source, l: l)
        }
    }

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            filterControls { sourcePicker.fixedSize() }
            filterControls { sourcePicker.frame(minWidth: 100, maxWidth: .infinity) }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .toolbar { followActions }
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

    /// Reading position controls live in the title bar while the logs are shown.
    @ToolbarContentBuilder private var followActions: some ToolbarContent {
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button(l("Sichtbare Zeilen kopieren", "Copy shown lines"), systemImage: "doc.on.doc") {
                ProjectFolder.copy(filter.apply(to: model.displayedLines).map(\.text).joined(separator: "\n"))
            }
            .disabled(model.displayedLines.isEmpty)
            .help(l("Alle Zeilen kopieren, die zum Filter passen", "Copy all lines that match the filter"))
            .accessibilityIdentifier("logs.copy-shown")
            if model.supportsLogHistory {
                Button(l("Ältere Zeilen laden", "Load older lines"), systemImage: "clock.arrow.circlepath", action: model.loadOlder)
                    .disabled(!model.canLoadOlder)
                    .help(l("Ältere Zeilen laden", "Load older lines"))
                    .accessibilityIdentifier("logs.older")
            }
            if model.isFollowingLogs {
                Button(l("Ansicht anhalten", "Pause view"), systemImage: "pause", action: model.pauseLogFollowing)
                    .disabled(model.logState != .ready && model.displayedLines.isEmpty)
                    .help(l("Leseposition halten und neue Zeilen weiter empfangen", "Keep your place while new lines arrive"))
                    .accessibilityIdentifier("logs.pause")
            } else {
                Button(l("Zurück zu Live", "Back to live"), systemImage: "arrow.down.to.line", action: model.returnToLive)
                    .help(l("Zu den neuesten Zeilen springen", "Jump to the newest lines"))
                    .accessibilityIdentifier("logs.live")
            }
        }
    }

    private func pageUp() -> KeyPress.Result {
        guard viewport.height > 0 else { return .ignored }
        model.pauseLogFollowing()
        position.scrollTo(y: max(0, viewport.minY - viewport.height * 0.9))
        return .handled
    }

    nonisolated private static func aboveEnd(_ geometry: ScrollGeometry) -> Bool {
        geometry.visibleRect.maxY + 2 < geometry.contentSize.height
    }
}

/// The columns in front of the text. A source without times or levels leaves no gap.
private struct LogColumns {
    let time, level: Bool

    init(lines: [GuestLogLine], wantsTime: Bool) {
        time = wantsTime && lines.contains { $0.ts != nil }
        level = lines.contains { $0.severity != .all }
    }
}

/// One log line in columns: time, level, text. Warnings and errors tint the row.
private struct LogRow: View {
    let line: GuestLogLine
    let columns: LogColumns
    @Environment(\.workspacePalette) private var palette
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if columns.time { Text(verbatim: Self.time(line.ts)).foregroundStyle(palette.muted) }
            if columns.level {
                Text(verbatim: "ERROR").hidden().overlay(alignment: .leading) {
                    Text(verbatim: line.severity == .all ? "" : line.severity.name)
                        .fontWeight(tone == nil ? .regular : .semibold)
                        .foregroundStyle(tone ?? palette.muted)
                }
            }
            Text(verbatim: line.text).foregroundStyle(palette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 2.5)
        .background(hovered ? palette.raised : tone?.opacity(0.10) ?? .clear)
        .overlay(alignment: .leading) { Rectangle().fill(tone ?? .clear).frame(width: 3) }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    private var tone: Color? {
        switch line.severity {
        case .warn: palette.warning
        case .error, .fatal: palette.danger
        default: nil
        }
    }

    /// Local HH:mm:ss for an ISO-8601 stamp; the raw value otherwise.
    static func time(_ stamp: String?) -> String {
        guard let stamp else { return "--:--:--" }
        let parsed = (try? Date(stamp, strategy: .iso8601))
            ?? (try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        guard let parsed else { return stamp }
        return parsed.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

/// Counts the lines that arrived while reading and jumps to them. Incoming
/// lines update only this button while the filtered rows stay still.
private struct PendingLogButton: View {
    let model: ProjectWindowModel
    let l: (String, String) -> String

    var body: some View {
        let count = model.unseenLogCount
        if count > 0 {
            Button(action: model.returnToLive) {
                Label(count == 1 ? l("1 neue Zeile", "1 new line") : l("\(count) neue Zeilen", "\(count) new lines"),
                      systemImage: "arrow.down")
                    .font(.callout.monospacedDigit())
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .help(l("Seit der Pause live empfangene Zeilen dieser Quelle, einschließlich ausgefilterter Zeilen.",
                    "Lines received live from this source since pausing, including filtered-out lines."))
            .accessibilityLabel(l("Neue Logzeilen", "New log lines"))
            .accessibilityValue(String(count))
            .accessibilityIdentifier("logs.pending")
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
