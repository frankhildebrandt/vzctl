import Foundation
import Synchronization

/// Only simulates host actions and read-only source responses. No service is contacted.
final class DiagnosticsFixture: Sendable {
    let folders: [URL]
    let state: URL
    private struct Checks { var ca = false, trusted = false, edge = false, bind = false }
    private let checks = Mutex(Checks())

    init(folders: [URL], state: URL) { self.folders = folders; self.state = state }

    private func json(_ data: [String: Any]) -> WireReply {
        .http(200, String(decoding: try! JSONSerialization.data(withJSONObject: data), as: UTF8.self))
    }

    private func doctor() -> WireReply {
        let c = checks.withLock { $0 }
        let rows: [[String: Any]] = [
            ["id":"dns.bind_helper","status":c.bind ? "ok" : "warn","message":c.bind ? "fixture bind ready" : "fixture bind missing",
             "details":["requires_helper":true]],
            ["id":"certs.host_trust","status":c.trusted ? "ok" : "warn","message":c.trusted ? "fixture CA trusted" : "fixture CA missing trust",
             "details":["present":c.ca,"trusted":c.trusted,"fingerprint":"fixture-fingerprint"]],
            ["id":"supervisor.health","status":c.edge ? "ok" : "warn","message":c.edge ? "fixture edge ready" : "fixture edge unavailable",
             "details":["vz_edge_ok":c.edge,"remediation":["edge":["action":"restart"]]]],
        ]
        let good = rows.count { $0["status"] as? String == "ok" }
        return json(["command":"doctor","status":good == rows.count ? "ok" : "warn","checks":rows,
                     "summary":["ok":good,"warnings":rows.count - good,"failures":0]])
    }

    func reply(_ request: WireRequest, _ attempt: Int) -> WireReply {
        switch (request.method, request.path) {
        case ("GET", "/v1/stacks"):
            return json(["stacks":[["id":"fixture","name":"Fixture","path":folders[0].path],
                                   ["id":"other","name":"Fixture","path":folders[1].path]]])
        case ("GET", "/v1/images"): return json(["images":[],"catalog":[]])
        case ("GET", "/v1/nets"): return json(["networks":[],"attachments":[]])
        case ("GET", "/v1/vms"): return json(["vms":[["id":"fixture/vm","state":"running"]]])
        case ("GET", "/v1/stacks/fixture/status"), ("GET", "/v1/stacks/other/status"):
            let name = request.path.contains("/other/") ? "other" : "fixture"
            return json(["sections":["stack":["ok":true,"data":["project":name,"phase":"running","items":[]]]]])
        case ("GET", "/v1/stacks/fixture/config"):
            let config = folders[0].appendingPathComponent("hypernetwork.config.yaml")
            guard let yaml = try? String(contentsOf: config, encoding: .utf8) else { return .http(404, "{}") }
            return .http(200, yaml, mime: "text/yaml")
        case ("GET", "/v1/projects/fixture/oidc/secret/capabilities"): return json(["staging": 1])
        case ("POST", "/v1/projects/fixture/oidc/secret"):
            do {
                let upload = try JSONDecoder().decode(ProjectSecretUpload.self, from: request.body)
                try ScopedDirectory.projectSecrets(state: state, project: "fixture", create: false).fill(upload)
                return json(["slot": upload.slot.uuidString])
            } catch { return .http(400, #"{"error":{"code":"bad_request"}}"#) }
        case ("GET", "/v1/doctor"): return doctor()
        case ("POST", "/v1/dns/bind-helper"):
            if attempt == 1 { return .http(500, #"{"error":{"code":"internal","message":"User canceled. (-128)"}}"#) }
            checks.withLock { $0.bind = true }
        case ("POST", "/v1/certs/ca/init"): checks.withLock { $0.ca = true }
        case ("POST", "/v1/certs/ca/install"): checks.withLock { $0.trusted = $0.ca }
        case ("POST", "/v1/services/edge/restart"): checks.withLock { $0.edge = true }
        case ("GET", "/v1/stacks/fixture/debug/sources"):
            return json(["sources":["dataSources":[
                "postgres":["default":"pg-read","via":"fixture/vm","entries":["pg-read"]],
                "mysql":["default":"mysql-read","via":"fixture/vm","entries":["mysql-read"]],
                "nats":["default":"nats/main","via":"fixture/vm","entries":["nats/main"]],
            ]]])
        case ("GET", "/v1/stacks/fixture/debug/doctor"): return json(["doctor":["ok":true,"checks":[]]])
        case ("POST", "/v1/stacks/fixture/debug/postgres/query"):
            return attempt == 1 ? json(["result":["rowCount":1,"rows":[["fixture-postgres-row"]]]]) :
                .http(400, #"{"error":{"code":"bad_request","message":"password=private-sentinel"}}"#)
        case ("POST", "/v1/stacks/fixture/debug/mysql/query"): return json(["result":["rowCount":1,"rows":[["fixture-mysql-row"]]]])
        case ("GET", "/v1/stacks/fixture/debug/nats/streams?source=nats%2Fmain"):
            return json(["streams":["fixture-orders-stream"]])
        case ("POST", "/v1/stacks/fixture/debug/nats/sub"): return json(["messages":[["data":"fixture-order-event"]]])
        case ("POST", "/v1/stacks/fixture/debug/nats/kv/get"): return json(["value":"fixture-stored-value"])
        default: return .http(404, #"{"error":{"code":"not_found"}}"#)
        }
        return json(["status":"ok"])
    }
}
