import SupervisorKit
import SwiftUI

/// State, job ID and log of the current image job.
struct ImageJobPanel: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let model: ImageResourceModel

    var body: some View {
        if let operation = model.operation, let state = model.runState {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("\(operation.action.label(l)) · \(operation.target)", systemImage: "terminal").font(.headline)
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(state.label(l)).accessibilityIdentifier("images.job.status")
                }
                if let id = model.jobID {
                    LabeledContent(l("Job-ID", "Job ID")) { Text(id).textSelection(.enabled).accessibilityIdentifier("images.job.id") }
                        .foregroundStyle(palette.muted)
                }
                if let message = model.jobMessage {
                    Text(message.text(l))
                        .foregroundStyle(state == .failed || state == .unavailable ? palette.warning : palette.muted)
                        .textSelection(.enabled)
                }
                if model.logMayHaveGap {
                    Text(l("Der Supervisor hält 500 Logzeilen vor. Ein älterer Abschnitt kann fehlen.", "The supervisor retains 500 log lines. Earlier output may be missing."))
                        .font(.caption).foregroundStyle(palette.muted)
                }
                log
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel()
        }
    }

    @ViewBuilder private var log: some View {
        if !model.log.isEmpty {
            LogConsole(lines: model.log)
                .frame(height: 155)
                .accessibilityIdentifier("images.job.logs")
        }
    }
}
