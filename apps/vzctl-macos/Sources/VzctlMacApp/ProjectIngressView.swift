import SupervisorKit
import SwiftUI

struct ProjectIngressView: View {
    let ingress: ProjectIngress
    @Environment(\.openURL) private var openURL
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(l("Ingress-Adressen", "Ingress addresses") + " (\(ingress.routes.count))", systemImage: WorkspaceSymbol.ingress)
                .font(.headline)
            ForEach(ingress.routes) { route in
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    link(route.endpoint)
                    if let target = route.to, !target.isEmpty {
                        Text("→ " + target).font(.callout).foregroundStyle(palette.muted)
                    }
                    if let requirements = route.requires, !requirements.isEmpty {
                        Text(requirements.joined(separator: " · ")).font(.caption)
                    }
                    if let alias = route.alias { link(alias) }
                }
            }
            if let failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warning) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }

    private func link(_ endpoint: ProjectIngress.Endpoint) -> some View {
        Button {
            failure = nil
            do {
                let url = try endpoint.webURL()
                openURL(url) { accepted in
                    if !accepted {
                        failure = l("Der Browser konnte die Adresse nicht öffnen.", "The browser could not open this address.")
                    }
                }
            } catch {
                failure = l("Ungültige Ingress-Adresse. Erlaubt sind HTTP und HTTPS.",
                            "Invalid ingress address. Use HTTP or HTTPS.")
            }
        } label: {
            Label(endpoint.host, systemImage: "arrow.up.right.square")
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.accent)
        .pointerStyle(.link)
        .help(endpoint.url ?? endpoint.host)
        .accessibilityIdentifier("stack.ingress." + endpoint.host)
    }
}
