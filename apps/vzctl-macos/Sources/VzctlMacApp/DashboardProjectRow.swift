import SupervisorKit
import SwiftUI

/// One project in the dashboard list. A click opens the project; stack
/// commands and forgetting live in the context menu and the trailing menu.
struct DashboardProjectItem<Content: View>: View {
    let project: SupervisorProject
    let operations: ProjectOperations
    let forgetDisabled: Bool
    let send: ((WorkspaceIntent) -> Void)?
    let select, forget: () -> Void
    @ViewBuilder let label: Content
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            Button(action: select) { label }
                .buttonStyle(DashboardButtonStyle(radius: 8))
                .accessibilityIdentifier("dashboard.open." + project.id)
                .help(project.path)
            Menu { menuItems } label: { Image(systemName: "ellipsis").foregroundStyle(palette.muted) }
                .menuIndicator(.hidden).buttonStyle(.borderless).fixedSize()
                .padding(.trailing, 8)
                .help(l("Weitere Aktionen", "More actions"))
                .accessibilityLabel(l("Weitere Aktionen: \(project.name)", "More actions: \(project.name)"))
                .accessibilityIdentifier("dashboard.more." + project.id)
        }
        .contextMenu { menuItems }
    }

    /// Project commands plus forget, shared by context and trailing menu.
    @ViewBuilder private var menuItems: some View {
        if let send { ProjectMenuItems(project: project, operations: operations, send: send) }
        Divider()
        Button(l("Projekt vergessen …", "Forget project…"), systemImage: "minus.circle", role: .destructive, action: forget)
            .disabled(forgetDisabled)
            .accessibilityIdentifier("dashboard.forget." + project.id)
    }
}

/// Name, shortened path, phase and health of one project.
struct DashboardProjectRow: View {
    let project: SupervisorProject
    let operations: ProjectOperations
    let refreshID: Int
    let openedAt: Date?
    let narrow: Bool
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: WorkspaceSymbol.project)
                .font(.system(size: 18, weight: .medium)).foregroundStyle(palette.accent)
                .frame(width: 36, height: 36)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name).font(.headline)
                    .lineLimit(1).truncationMode(.middle)
                Text(verbatim: MountBinding.displayPath(project.path)).font(.caption.monospaced()).foregroundStyle(palette.muted)
                    .lineLimit(1).truncationMode(.middle)
                if narrow {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 7) { phase; date }
                        VStack(alignment: .leading, spacing: 3) { phase; date }
                    }
                }
                statusDetail
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !narrow {
                VStack(alignment: .trailing, spacing: 5) { phase; date }.fixedSize()
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: refreshID) {
            while !Task.isCancelled {
                await operations.refreshStatus()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    @ViewBuilder private var date: some View {
        if let openedAt {
            Text(openedAt, format: .dateTime.year().month().day().hour().minute().locale(l.locale))
                .font(.caption).foregroundStyle(palette.muted)
        }
    }

    @ViewBuilder private var phase: some View {
        if let status = operations.status, operations.statusError == nil {
            let style: (symbol: String, color: Color) = switch status.inventory?.phase {
            case "running": ("play.circle", palette.positive)
            case "down": ("pause.circle", palette.muted)
            case "starting", "stopping", "reconciling": ("arrow.triangle.2.circlepath", palette.accent)
            case "partial": ("circle.lefthalf.filled", palette.warning)
            case "failed": ("exclamationmark.octagon", palette.danger)
            default: ("questionmark.circle", palette.muted)
            }
            WorkspaceStatusPill(title: status.phaseLabel(l), symbol: style.symbol, color: style.color)
        }
    }

    @ViewBuilder private var statusDetail: some View {
        if let error = operations.statusError {
            Label(error.text(l), systemImage: "exclamationmark.triangle").font(.caption)
                .foregroundStyle(palette.warning)
        } else if let status = operations.status {
            if let health = status.health, let warning = health.dashboardWarning(l) {
                let critical = health.summary.health == "critical"
                Label(warning, systemImage: critical ? "exclamationmark.octagon" : "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(critical ? palette.danger : palette.warning)
                    .lineLimit(2).help(warning)
            } else if status.health?.summary.health != "ok" {
                Label(l("Dienstzustand unbekannt", "Unknown service health"), systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(palette.muted)
            }
        }
        if operations.busy, let operation = operations.operation {
            Label(operation.label(l) + (operations.job?.progress.map { " · \($0.percent) %" } ?? " …"),
                  systemImage: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(palette.accent)
        }
    }
}
