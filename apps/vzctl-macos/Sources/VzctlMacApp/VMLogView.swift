import AppKit
import SupervisorKit
import SwiftUI

struct VMLogView: View {
    let model: ProjectWindowModel
    let vm: ProjectVM?
    let l: (String, String) -> String
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        // The dock tab above already says "Live Logs"; this row picks the source.
        HStack(spacing: 12) {
            Text(l("Quelle", "Source")).foregroundStyle(palette.muted)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(model.sources) { source in
                        Button(source.name) { model.selectSource(source.name) }
                            .buttonStyle(.bordered)
                            .tint(model.selectedSource == source.name ? palette.accent : palette.muted)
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
    @State private var scrollingByHand = false
    @State private var position = ScrollPosition(idType: GuestLogLine.ID.self)
    @State private var viewport = CGRect.zero
    @AppStorage("logs.showTime") private var showTime = false
    @Environment(\.workspacePalette) private var palette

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
            Toggle(l("Zeit", "Time"), isOn: $showTime)
                .toggleStyle(.button)
                .help(l("Zeitstempel vor jeder Zeile anzeigen", "Show a timestamp before each line"))
                .accessibilityIdentifier("logs.time")
        }
        .padding(.horizontal, 20)
        HStack {
            if model.supportsLogHistory {
                Button(l("Ältere Zeilen laden", "Load older lines"), action: model.loadOlder)
                    .disabled(!model.canLoadOlder)
                    .accessibilityIdentifier("logs.older")
            }
            if model.isFollowingLogs {
                let canPause = model.logState == .ready || !model.displayedLines.isEmpty
                Button(l("Ansicht anhalten", "Pause view"), systemImage: "pause", action: model.pauseLogFollowing)
                    .disabled(!canPause)
                    // The default disabled tint is barely visible on the dark canvas.
                    .foregroundStyle(canPause ? palette.accent : palette.muted)
                    .help(l("Leseposition halten und neue Zeilen weiter empfangen", "Keep your place while new lines arrive"))
                    .accessibilityIdentifier("logs.pause")
            } else {
                Button(l("Zurück zu Live", "Back to live"), systemImage: "arrow.down.to.line", action: model.returnToLive)
                    .accessibilityIdentifier("logs.live")
                PendingLogCount(model: model, l: l)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 5)
        LoadStatus(state: model.historyState)

        let rows = filter.apply(to: model.displayedLines)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(rows) { line in
                    Button { detail = line } label: {
                        LogRow(line: line, showTime: showTime)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(line.text)
                    .accessibilityValue(line.severity.rawValue >= GuestLogLevel.warn.rawValue ? line.severity.name : "")
                    .accessibilityHint(l("Zeilendetails öffnen", "Open line details"))
                    .onKeyPress(.pageUp, action: pageUp)
                }
            }
            .scrollTargetLayout()
            .font(.system(.body, design: .monospaced))
            .padding(.horizontal, 20)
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
        .sheet(item: $detail) { line in
            LogLineDetail(line: line, source: source, l: l)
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

/// One log line: optional time, a badge for warnings and errors, the text.
private struct LogRow: View {
    let line: GuestLogLine
    let showTime: Bool
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if showTime { Text(verbatim: Self.time(line.ts)).foregroundStyle(palette.muted) }
            if let color = tone {
                Text(verbatim: line.severity.name)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            }
            Text(verbatim: line.text).foregroundStyle(tone ?? palette.ink)
        }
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

// Incoming lines update this label while the filtered rows stay still.
private struct PendingLogCount: View {
    let model: ProjectWindowModel
    let l: (String, String) -> String

    var body: some View {
        let count = model.unseenLogCount
        if count > 0 {
            Text(count == 1 ? l("1 neue Zeile", "1 new line") : l("\(count) neue Zeilen", "\(count) new lines"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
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
