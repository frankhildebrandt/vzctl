import SupervisorKit
import SwiftUI

/// Image, name, environment, ports and command for `docker run`.
struct ContainerRunForm: View {
    @Environment(\.language) private var l
    @Environment(\.dismiss) private var dismiss
    @State private var image = ""
    @State private var name = ""
    @State private var env = ""
    @State private var ports = ""
    @State private var volumes = ""
    @State private var cmd = ""
    let submit: (ContainerRunRequest) -> Void

    var body: some View {
        Form {
            TextField("Image", text: $image, prompt: Text("alpine:latest"))
                .accessibilityIdentifier("resources.run.image")
            TextField("Name", text: $name)
                .accessibilityIdentifier("resources.run.name")
            TextField(l("Umgebung (KEY=VALUE je Zeile)", "Environment (KEY=VALUE per line)"), text: $env, axis: .vertical)
                .accessibilityIdentifier("resources.run.env")
            TextField(l("Ports (Host:Gast je Zeile)", "Ports (host:guest per line)"), text: $ports, axis: .vertical)
                .accessibilityIdentifier("resources.run.ports")
            TextField(l("Volumes (Name oder Mac-Ordner:Ziel je Zeile)", "Volumes (name or Mac folder:target per line)"),
                      text: $volumes, axis: .vertical)
                .accessibilityIdentifier("resources.run.volumes")
            TextField(l("Befehl und Argumente (je eine Zeile)", "Command and arguments (one per line)"), text: $cmd, axis: .vertical)
            HStack {
                Spacer()
                Button(l("Abbrechen", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l("Erstellen", "Create")) {
                    submit(ContainerRunRequest(image: image.trimmingCharacters(in: .whitespacesAndNewlines),
                                               name: name.isEmpty ? nil : name, env: lines(env),
                                               ports: lines(ports), volumes: lines(volumes), cmd: lines(cmd)))
                }.keyboardShortcut(.defaultAction).disabled(image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("resources.run.submit")
            }
        }
        .formStyle(.grouped).padding().frame(width: 520)
    }
    private func lines(_ value: String) -> [String] {
        value.split(whereSeparator: \.isNewline).map(String.init)
    }
}
