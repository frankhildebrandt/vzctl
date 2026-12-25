import SupervisorKit
import SwiftUI

/// The log lines of one source. The view follows new lines until the reader
/// scrolls up. Only this view changes with every incoming line.
struct LogLineList: View {
    let model: ProjectWindowModel
    let source: String
    let filter: GuestLogFilter
    let showTime: Bool
    let l: (String, String) -> String
    @State private var detail: GuestLogLine?
    @State private var scrollingByHand = false
    @State private var position = ScrollPosition(idType: GuestLogLine.ID.self)
    @State private var viewport = CGRect.zero

    var body: some View {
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
        .toolbar { followActions }
        .sheet(item: $detail) { line in
            LogLineDetail(line: line, source: source, l: l)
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
