import SupervisorKit
import SwiftUI

/// One Git source: branch, HEAD, distance to upstream, state and the
/// commits an update would bring.
struct SourceCard: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let source: StackSources.Source
    let actionsDisabled: Bool
    let switchBranch, returnToOriginalBranch, reset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label(source.name, systemImage: source.kind == "url" ? "externaldrive.connected.to.line.below" : "folder")
                    .font(.headline)
                Spacer(minLength: 8)
                if source.temporaryBranch != nil {
                    WorkspaceStatusPill(title: l("Temporär", "Temporary"), symbol: "clock", color: palette.accent)
                } else {
                    SourceStatePill(state: source.state)
                }
            }
            facts
            Text(source.dir).font(.caption.monospaced()).foregroundStyle(palette.muted)
                .textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(source.dir)
            if let error = source.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.warning).textSelection(.enabled)
            }
            if source.dirty, source.state != .dirty {
                Label(l("Lokale Änderungen", "Local changes"), systemImage: "pencil.circle")
                    .font(.caption).foregroundStyle(palette.warning)
            }
            if !source.commits.isEmpty { commits }
            if source.canManageWorktree { worktreeActions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sources.source." + source.name)
    }

    private var facts: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { factLabels }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 5) { factLabels }
        }
        .foregroundStyle(palette.muted)
    }

    @ViewBuilder private var factLabels: some View {
        Label(branch, systemImage: "arrow.triangle.branch").lineLimit(1).truncationMode(.middle).help(branch)
        if let head = source.head { Text(head.prefix(7)).font(.body.monospaced()).textSelection(.enabled) }
        if let upstream = source.upstream {
            Text("→ " + upstream).lineLimit(1).truncationMode(.middle).help(upstream)
        }
        if source.ahead > 0 || source.behind > 0 {
            Text("↑\(source.ahead) ↓\(source.behind)").monospacedDigit()
                .help(l("Lokal voraus / Upstream voraus", "Ahead locally / ahead upstream"))
        }
    }

    /// `auto` follows the checkout; the detected branch is what counts.
    private var branch: String {
        if let temporaryBranch = source.temporaryBranch { return temporaryBranch }
        let current = source.branch ?? l("kein Branch", "no branch")
        return source.tracking == "auto" ? current + " (auto)" : current
    }

    private var worktreeActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { worktreeButtons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { worktreeButtons }
            }
        }
        .disabled(actionsDisabled)
    }

    @ViewBuilder private var worktreeButtons: some View {
        Button(l("Branch wechseln …", "Switch branch…"), systemImage: "arrow.triangle.branch", action: switchBranch)
            .accessibilityIdentifier("sources.worktree.switch." + source.name)
        if let branch = source.returnBranch {
            Button(action: returnToOriginalBranch) {
                Label(l("Zurück zu \(branch)", "Return to \(branch)"), systemImage: "arrow.uturn.backward")
                    .lineLimit(1).truncationMode(.middle)
            }
            .accessibilityIdentifier("sources.worktree.return." + source.name)
        }
        Button(l("Worktree zurücksetzen …", "Reset worktree…"), systemImage: "arrow.counterclockwise", action: reset)
            .accessibilityIdentifier("sources.worktree.reset." + source.name)
    }

    private var commits: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(l("Neue Commits", "New commits") + " (\(source.commits.count))").font(.subheadline.weight(.semibold))
            ForEach(source.commits) { commit in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(commit.sha.prefix(7)).font(.caption.monospaced()).foregroundStyle(palette.muted)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(commit.subject).lineLimit(2)
                        Text(commit.author + " · " + when(commit.date)).font(.caption).foregroundStyle(palette.muted)
                    }
                }
                .textSelection(.enabled)
            }
        }
    }

    private func when(_ text: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: text) else { return text }
        return date.formatted(.relative(presentation: .named).locale(l.locale))
    }
}

struct SourceStatePill: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let state: StackSources.State

    var body: some View {
        WorkspaceStatusPill(title: title, symbol: symbol, color: color)
    }

    private var title: String {
        switch state {
        case .upToDate: l("Aktuell", "Up to date")
        case .updateAvailable: l("Update verfügbar", "Update available")
        case .dirty: l("Lokale Änderungen", "Local changes")
        case .diverged: l("Abgewichen", "Diverged")
        case .detached: l("HEAD ohne Branch", "Detached HEAD")
        case .wrongBranch: l("Anderer Branch", "Other branch")
        case .noUpstream: l("Kein Upstream", "No upstream")
        case .missing: l("Fehlt", "Missing")
        case .error: l("Fehler", "Error")
        case .unknown: l("Unbekannt", "Unknown")
        }
    }

    private var symbol: String {
        switch state {
        case .upToDate: "checkmark.circle"
        case .updateAvailable: "arrow.down.circle"
        case .dirty: "pencil.circle"
        case .error: "xmark.octagon"
        case .noUpstream, .unknown: "questionmark.circle"
        default: "exclamationmark.triangle"
        }
    }

    private var color: Color {
        switch state {
        case .upToDate: palette.positive
        case .updateAvailable: palette.accent
        case .error: palette.danger
        case .noUpstream, .unknown: palette.muted
        default: palette.warning
        }
    }
}
