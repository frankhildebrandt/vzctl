import SupervisorKit
import SwiftUI

@main
struct VzctlMacApp: App {
    var body: some Scene {
        WindowGroup("vzctl Native Beta") {
            SupervisorStatusView()
        }
        .defaultSize(width: 520, height: 260)
    }
}

private struct SupervisorStatusView: View {
    private enum Connection {
        case connecting
        case online(version: String)
        case unavailable
    }

    @State private var connection: Connection = .connecting
    @State private var check = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Supervisor").font(.title2.bold())
            switch connection {
            case .connecting:
                ProgressView("Verbindung wird geprüft …").controlSize(.small)
            case .online(let version):
                Label("Verbunden", systemImage: "checkmark.circle")
                LabeledContent("Version", value: version)
            case .unavailable:
                Label("Supervisor nicht erreichbar", systemImage: "exclamationmark.circle")
                Text("Prüfe, ob der Supervisor läuft und die API-Verbindung richtig eingerichtet ist.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
        .toolbar {
            Button("Verbindung prüfen", systemImage: "arrow.clockwise") { check += 1 }
                .keyboardShortcut("r")
        }
        .task(id: check) {
            connection = .connecting
            do {
                let client = SupervisorClient(endpoint: try SupervisorEndpoint.resolve())
                let version = try await client.version()
                try Task.checkCancellation()
                connection = .online(version: version)
            } catch {
                if !Task.isCancelled { connection = .unavailable }
            }
        }
    }
}
