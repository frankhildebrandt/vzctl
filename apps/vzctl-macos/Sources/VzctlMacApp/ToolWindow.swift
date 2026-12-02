import NativeToolsKit
import SwiftUI

struct ToolCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Werkzeuge") {
            Button("Web-Werkzeuge öffnen") { openWindow(id: "native-web-tools") }
                .keyboardShortcut("t", modifiers: [.command, .option])
        }
    }
}

struct ToolWindow: View {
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
                Text("Topologie").font(.headline)
                NativeToolView(session: graph)
                    .accessibilityIdentifier("tool.graph")
                if let error = graph.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                } else {
                    Text(graph.nodePosition.map { "Position \(Int($0.x.rounded())), \(Int($0.y.rounded()))" }
                         ?? "Graph wird geladen …")
                        .monospacedDigit()
                        .accessibilityIdentifier("tool.position")
                }
            }
            .padding()
            .frame(minWidth: 280)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Testterminal").font(.headline)
                    Spacer()
                    Button("Sitzung schließen") { terminal.close() }
                        .disabled(terminal.closed)
                        .accessibilityIdentifier("tool.close")
                }
                NativeToolView(session: terminal)
                    .accessibilityIdentifier("tool.terminal")
                HStack {
                    Text(terminal.error ?? (terminal.closed ? "Beendet" : terminal.ready ? "Bereit" : "Wird geladen …"))
                        .accessibilityIdentifier("tool.state")
                    Spacer()
                    if let columns = terminal.columns, let rows = terminal.rows {
                        Text("\(columns) × \(rows)").monospacedDigit()
                            .accessibilityIdentifier("tool.size")
                    }
                }
                LabeledContent("Letzte Eingabe") {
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
