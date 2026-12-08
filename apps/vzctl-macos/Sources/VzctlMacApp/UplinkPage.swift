import SupervisorKit
import SwiftUI

/// OIDC uplink of one project, stored in its hypernetwork.config.yaml.
struct UplinkPage: View {
    @Environment(\.language) private var l
    let project: SupervisorProject
    let client: SupervisorClient

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: "OIDC", symbol: "key",
                       detail: l("Anmeldung vor den Ingress-Diensten dieses Projekts.",
                                 "Sign-in in front of this project's ingress services.")) { EmptyView() }
            Form { UplinkEditor(scope: .stack(URL(fileURLWithPath: project.path)), client: client) }
                .workspaceForm()
                .pageColumn()
        }
    }
}
