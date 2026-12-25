import SupervisorKit
import SwiftUI

/// Says in one sentence where the stack stands and offers the step that
/// follows. The title bar carries the full stack actions, so the card's
/// button stays a plain shortcut rather than a second prominent call.
struct NextStepCard: View {
    let step: StackNextStep
    let allows: (StackOperation) -> Bool
    let run: (StackOperation) -> Void
    let readPlan: () -> Void
    var navigate: ((WorkspacePage) -> Void)?
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        if let content {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { text(content); Spacer(minLength: 10); buttons }
                VStack(alignment: .leading, spacing: 10) { text(content); buttons }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel(padding: 14)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("stack.next-step")
        }
    }

    private struct Content { let symbol, title, detail: String; let color: Color }

    private func text(_ content: Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: content.symbol).font(.title3).foregroundStyle(content.color).frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(content.title).fontWeight(.semibold).foregroundStyle(palette.ink)
                Text(content.detail).font(.callout).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var content: Content? {
        switch step {
        case .loading, .working: nil
        case .unavailable:
            Content(symbol: "bolt.horizontal.circle",
                    title: l("Zustand nicht aktuell", "State is out of date"),
                    detail: l("Aktionen sind gesperrt, bis der Supervisor wieder antwortet.",
                              "Actions are unavailable until the supervisor responds again."), color: palette.warning)
        case .locked(let step):
            Content(symbol: "arrow.triangle.2.circlepath",
                    title: l("Ein anderer Vorgang arbeitet an diesem Stack", "Another operation is working on this stack"),
                    detail: (step.map { l("Schritt: \($0). ", "Step: \($0). ") } ?? "")
                        + l("Sobald er fertig ist, sind Aktionen wieder möglich.", "Actions become available once it finishes."),
                    color: palette.accent)
        case .recover(let resumable):
            Content(symbol: "arrow.uturn.forward.circle",
                    title: l("Ein Vorgang wurde unterbrochen", "An operation was interrupted"),
                    detail: resumable
                        ? l("Setze ihn fort oder brich ihn ab. Danach ist der Stack wieder bedienbar.", "Resume or abort it. The stack is usable again afterwards.")
                        : l("Die Konfiguration hat sich geändert. Brich den alten Vorgang ab und wende neu an.", "The configuration changed. Abort the old operation, then apply again."),
                    color: palette.warning)
        case .declare:
            Content(symbol: "plus.square.dashed", title: l("Noch keine VM im Projekt", "No VM in this project yet"),
                    detail: l("Lege eine VM an oder zeichne Netze und VMs in der Topologie. Danach genügt Up.",
                              "Create a VM, or draw networks and VMs in the topology. Then run Up."), color: palette.accent)
        case .start:
            Content(symbol: "play.circle", title: l("Der Stack ist gestoppt", "The stack is stopped"),
                    detail: l("Up startet die VMs und legt Fehlendes an. Daten bleiben erhalten.",
                              "Up starts the VMs and creates whatever is missing. Data is kept."), color: palette.accent)
        case .connect(let place):
            Content(symbol: "externaldrive.badge.xmark", title: place.problem?.text(l) ?? "",
                    detail: place.remedy?.text(l) ?? "", color: palette.warning)
        case .startMissing(let running, let total):
            Content(symbol: "circle.lefthalf.filled", title: l("\(running) von \(total) VMs laufen", "\(running) of \(total) VMs are running"),
                    detail: l("Up startet die übrigen VMs.", "Up starts the remaining VMs."), color: palette.warning)
        case .inspect:
            Content(symbol: "stethoscope", title: l("Hier stimmt etwas nicht", "Something is wrong here"),
                    detail: l("Doctor prüft Host, DNS, Zertifikate und Dienste und bietet passende Reparaturen an.",
                              "Doctor checks host, DNS, certificates and services and offers matching repairs."), color: palette.danger)
        case .apply(let changes, let breaking):
            Content(symbol: breaking ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath",
                    title: changes == 1 ? l("1 Änderung steht aus", "1 change pending") : l("\(changes) Änderungen stehen aus", "\(changes) changes pending"),
                    detail: breaking ? l("Darunter destruktive Änderungen. Prüfe den Plan vor Apply.", "Some are destructive. Review the plan before Apply.")
                                     : l("Apply bringt den Stack auf den Stand der Konfiguration.", "Apply brings the stack in line with the configuration."),
                    color: breaking ? palette.warning : palette.accent)
        case .upToDate:
            Content(symbol: "checkmark.circle", title: l("Alles aktuell", "Everything up to date"),
                    detail: l("Stack und hypernetwork.config.yaml stimmen überein.", "The stack matches hypernetwork.config.yaml."),
                    color: palette.positive)
        case .review:
            Content(symbol: "list.bullet.rectangle", title: l("Konfiguration geändert?", "Changed the configuration?"),
                    detail: l("Plan zeigt, was Apply tun würde. Dabei ändert sich nichts.", "Plan shows what Apply would do, without changing anything."),
                    color: palette.accent)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 8) {
            switch step {
            case .start, .startMissing: primary("Up", .up)
            case .apply: primary("Apply", .apply)
            case .recover(let resumable):
                if resumable { primary(l("Fortsetzen", "Resume"), .resume) }
                Button(l("Abbrechen …", "Abort…")) { run(.abort) }.disabled(!allows(.abort))
            case .review: Button(l("Plan ansehen", "View plan"), action: readPlan)
            case .inspect: if let navigate { Button(l("Doctor öffnen", "Open Doctor")) { navigate(.doctor) } }
            case .declare: if let navigate { Button(l("Topologie öffnen", "Open topology")) { navigate(.topology) } }
            case .connect, .unavailable, .locked, .upToDate, .loading, .working: EmptyView()
            }
        }
    }

    private func primary(_ title: String, _ action: StackOperation) -> some View {
        Button(title, systemImage: action.symbol) { run(action) }
            .disabled(!allows(action))
            .accessibilityIdentifier("stack.next." + action.rawValue)
    }
}
