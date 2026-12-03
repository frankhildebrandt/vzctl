import SupervisorKit
import NativeToolsKit
import SwiftUI

struct ToolCommands: Commands {
    let l: NativeLanguage
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu(l("Werkzeuge", "Tools")) {
            Button(l("Web-Werkzeuge öffnen", "Open web tools")) { openWindow(id: "native-web-tools") }
                .keyboardShortcut("t", modifiers: [.command, .option])
        }
    }
}

struct ToolWindow: View {
    @Environment(\.language) private var l
    @State private var graph: NativeToolSession
    @State private var terminal: NativeToolSession

    init() {
        let windowID = UUID()
        _graph = State(initialValue: NativeToolSession(tool: .graph, windowID: windowID, scopeID: "edge-dmz"))
        _terminal = State(initialValue: NativeToolSession(tool: .terminal, windowID: windowID, scopeID: "edge-dmz/host"))
    }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                Text(l("Topologie", "Topology")).font(.headline)
                NativeToolView(session: graph, language: l)
                    .accessibilityIdentifier("tool.graph")
                if let error = graph.error {
                    Label(error.text(l), systemImage: "exclamationmark.triangle")
                } else {
                    Text(graph.nodePosition.map { "Position \(Int($0.x.rounded())), \(Int($0.y.rounded()))" }
                         ?? l("Graph wird geladen …", "Loading graph…"))
                        .monospacedDigit()
                        .accessibilityIdentifier("tool.position")
                }
            }
            .padding()
            .frame(minWidth: 280)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(l("Testterminal", "Test terminal")).font(.headline)
                    Spacer()
                    Button(l("Sitzung schließen", "Close session")) { terminal.close() }
                        .disabled(terminal.closed)
                        .accessibilityIdentifier("tool.close")
                }
                NativeToolView(session: terminal, language: l)
                    .accessibilityIdentifier("tool.terminal")
                HStack {
                    Text(terminal.error?.text(l) ?? (terminal.closed ? l("Beendet", "Closed") : terminal.ready ? l("Bereit", "Ready") : l("Wird geladen …", "Loading…")))
                        .accessibilityIdentifier("tool.state")
                    Spacer()
                    if let columns = terminal.columns, let rows = terminal.rows {
                        Text("\(columns) × \(rows)").monospacedDigit()
                            .accessibilityIdentifier("tool.size")
                    }
                }
                LabeledContent(l("Letzte Eingabe", "Last input")) {
                    Text(verbatim: terminal.lastInput.debugDescription)
                        .lineLimit(1)
                        .accessibilityIdentifier("tool.input")
                }
                .font(.caption)
            }
            .padding()
            .frame(minWidth: 300)
        }
        .frame(minWidth: 650, minHeight: 360)
        .onDisappear {
            graph.close()
            terminal.close()
        }
    }
}
