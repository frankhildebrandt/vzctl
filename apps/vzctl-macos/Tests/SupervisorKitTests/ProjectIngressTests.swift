import Foundation
import Testing
@testable import SupervisorKit

@Test func stackStatusPreservesIngressTargetsAndValidatesBrowserAddresses() throws {
    let response = #"""
        {"sections":{"ingress":{"data":{"enabled":true,"routes":[
          {"host":"web.svc.example.vz.test","url":"https://web.svc.example.vz.test:8443","to":"web:8080",
           "requires":["oidc"],"alias":{"host":"web.localhost","url":"https://web.localhost:8443"}},
          {"host":"invalid","url":"file:///tmp/project"},
          {"host":"invalid-control","url":"https://example.test/\nunsafe"},
          {"host":"dev.test"}
        ]}}}}
        """#
    let status = try JSONDecoder().decode(StackStatus.self, from: Data(response.utf8))
    let ingress = try #require(status.ingress)
    #expect(ingress.enabled)
    let routes = ingress.routes
    try #require(routes.count == 4)
    #expect(try routes[0].endpoint.webURL().absoluteString == "https://web.svc.example.vz.test:8443")
    #expect(try routes[0].alias?.webURL().absoluteString == "https://web.localhost:8443")
    #expect(routes[0].to == "web:8080")
    #expect(routes[0].requires == ["oidc"])
    #expect(throws: SettingsError.invalidURL) { try routes[1].endpoint.webURL() }
    #expect(throws: SettingsError.invalidURL) { try routes[2].endpoint.webURL() }
    #expect(try routes[3].endpoint.webURL().host == "dev.test")
    let old = try JSONDecoder().decode(StackStatus.self, from: Data(#"{"sections":{}}"#.utf8))
    #expect(old.ingress == nil)
}
