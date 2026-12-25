import SupervisorKit
import SwiftUI

/// Serial output of one VM, reloaded while the VM runs.
struct VMSerialLog: View {
    @Environment(\.language) private var l
    let client: SupervisorClient
    let id: String
    let running: Bool
    @State private var lines: [String]?
    @State private var error: NativeMessage?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error {
                Label(error.text(l), systemImage: "exclamationmark.triangle").textSelection(.enabled)
            }
            if let lines {
                if lines.isEmpty {
                    Text(l("Keine seriellen Logzeilen vorhanden.", "No serial log lines available."))
                } else {
                    LogConsole(lines: lines)
                }
            } else if error == nil {
                ProgressView().controlSize(.small).accessibilityLabel(l("Wird geladen", "Loading"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vm.serial")
        .task(id: running) {
            repeat {
                await load()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            } while running
        }
    }

    private func load() async {
        do {
            let latest = try await client.serialLog(id: id)
            try Task.checkCancellation()
            lines = latest
            error = nil
        } catch let issue as SupervisorAPIError where !running && issue.message.hasPrefix("serial log missing:") {
            lines = []
        } catch {
            if !Task.isCancelled { self.error = NativeMessage(error) }
        }
    }
}
