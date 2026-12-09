import SupervisorKit
import SwiftUI

struct ProjectJobView: View {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.language) private var l
    let operation: String
    let model: ProjectOperations
    @State private var confirmsCancel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack { heading; Spacer(minLength: 10); cancel; status }
                VStack(alignment: .leading, spacing: 6) { heading; HStack { status; cancel } }
            }
            if let id = model.jobID {
                Text(l("Job-ID · ", "Job ID · ") + id)
                    .font(.caption.monospaced()).foregroundStyle(palette.muted).textSelection(.enabled)
                    .accessibilityIdentifier("stack.job-id")
            }
            if let job = model.job {
                if let progress = job.progress {
                    ProgressView(value: Double(progress.percent), total: 100) {
                        Text(progress.label ?? l("Fortschritt", "Progress")).font(.callout)
                    } currentValueLabel: {
                        Text("\(progress.percent) %").monospacedDigit()
                    }
                    .progressViewStyle(JobProgressStyle(accent: palette.accent, track: palette.line))
                }
                if !job.log.isEmpty {
                    HStack {
                        Label(l("Fortschrittslog", "Progress log"), systemImage: "text.alignleft")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button(l("Log kopieren", "Copy log"), systemImage: "doc.on.doc") {
                            ProjectFolder.copy(job.log.joined(separator: "\n"))
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help(l("Log kopieren", "Copy log"))
                    }
                    ScrollView {
                        Text(verbatim: job.log.joined(separator: "\n"))
                            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    .frame(height: min(212, max(50, CGFloat(job.log.count) * 19 + 20)))
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .defaultScrollAnchor(.top, for: .alignment)
                    .background(palette.console, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.line).allowsHitTesting(false) }
                }
            } else if model.busy {
                ProgressView(l("Auftrag wird geladen …", "Loading job…")).controlSize(.small)
            }
            if let message = model.operationError {
                Label {
                    Text(message.text(l)).textSelection(.enabled)
                } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(palette.warning) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
        .sheet(isPresented: $confirmsCancel) {
            ConfirmationSheet(id: "stack.cancel-job", title: l("Auftrag abbrechen?", "Cancel job?"),
                              message: l("Bereits ausgeführte Schritte bleiben bestehen. Der Vorgang lässt sich danach über das Journal fortsetzen oder verwerfen.",
                                         "Completed steps are kept. You can resume or discard the operation from the journal afterwards."),
                              action: l("Auftrag abbrechen", "Cancel job")) { model.cancelJob() }
        }
    }

    @ViewBuilder private var cancel: some View {
        if model.busy, model.jobID != nil {
            Button(model.cancelling ? l("Wird abgebrochen …", "Cancelling…") : l("Auftrag abbrechen …", "Cancel job…")) { confirmsCancel = true }
                .controlSize(.small)
                .disabled(model.cancelling)
                .accessibilityIdentifier("stack.job-cancel")
        }
    }

    private var heading: some View {
        Label {
            Text(l("Auftrag", "Job") + " · " + operation).font(.headline)
        } icon: {
            Image(systemName: "terminal").foregroundStyle(palette.accent)
        }
    }

    @ViewBuilder private var status: some View {
        if let job = model.job {
            let style: (title: String, symbol: String, color: Color) = switch job.status {
            case .queued: (l("In Warteschlange", "Queued"), "clock", palette.muted)
            case .running: (l("Läuft", "Running"), "arrow.triangle.2.circlepath", palette.accent)
            case .succeeded: (l("Abgeschlossen", "Completed"), "checkmark.circle", palette.positive)
            case .failed: (l("Fehlgeschlagen", "Failed"), "exclamationmark.octagon", palette.danger)
            }
            let stale = model.operationError != nil && (job.status == .running || job.status == .queued)
            let title = stale ? l("Letzter bekannter Stand · ", "Last known status · ") + style.title : style.title
            WorkspaceStatusPill(title: title, symbol: style.symbol, color: stale ? palette.muted : style.color)
                .accessibilityIdentifier("stack.job-status")
        }
    }
}

private struct JobProgressStyle: ProgressViewStyle {
    let accent, track: Color

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            configuration.label
            HStack(spacing: 10) {
                GeometryReader { geometry in
                    Capsule().fill(track)
                        .overlay(alignment: .leading) {
                            Capsule().fill(accent)
                                .frame(width: geometry.size.width * (configuration.fractionCompleted ?? 0))
                        }
                }
                .frame(height: 7)
                configuration.currentValueLabel.font(.callout.weight(.semibold))
            }
        }
    }
}
