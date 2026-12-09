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
        // A new job clears model.log while SwiftUI can still evaluate rows of its predecessor.
        let lines = model.log
        if !lines.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(lines.indices, id: \.self) { index in
                        Text(verbatim: lines[index]).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .defaultScrollAnchor(.bottom)
            .frame(height: 155)
            .background(palette.console, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line).allowsHitTesting(false) }
            .accessibilityIdentifier("images.job.logs")
        }
    }
}
