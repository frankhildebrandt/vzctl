import Foundation
import VzDaemonKit

extension SupervisorServer {
    /// Parses `routes` of a `route.apply` / `route.plan` request; nil when
    /// the caller does not manage member routes (key absent).
    func memberRouteSpecs(from value: JSONValue?) throws -> [MemberRouteSpec]? {
        guard let value else { return nil }
        guard case let .array(items) = value else {
            throw RouteApplyError.invalid("routes must be an array")
        }
        return try items.map(MemberRouteSpec.init(json:))
    }

    /// Desired member routes of `project` for every running VM; empty when
    /// the caller does not manage member routes. An empty `specs` list still
    /// plans an empty set per member so removed routes get cleaned up.
    func memberRoutePlan(
        project: String?,
        specs: [MemberRouteSpec]?,
        snapshot: NetworkSnapshot,
        running: [HelperRecord]
    ) throws -> [String: [StaticRoute]] {
        guard let specs else { return [:] }
        guard let project else {
            throw RouteApplyError.invalid("routes require a project")
        }
        return try MemberRoutes.plan(
            project: project,
            specs: specs,
            networks: snapshot.networks,
            attachments: snapshot.attachments,
            memberVMs: Set(running.map(\.vmID))
        )
    }

    /// Runs the guest `member-routes` helper on every planned VM.
    ///
    /// A VM with routes fails the apply when the guest rejects them. A VM
    /// with an empty set only cleans up, so a guest without the helper
    /// (older guest utils, non-Linux) is skipped instead of failing.
    func applyMemberRoutes(
        _ plan: [String: [StaticRoute]]
    ) throws -> (results: [JSONValue], changed: Bool) {
        var results: [JSONValue] = []
        var anyChanged = false
        for vmID in plan.keys.sorted() {
            let routes = plan[vmID] ?? []
            let changed: Bool
            do {
                changed = try runMemberRoutes(vmID: vmID, routes: routes)
            } catch where routes.isEmpty {
                continue
            }
            anyChanged = anyChanged || changed
            emit(type: "route.member.applied", data: ["vm_id": .string(vmID), "changed": .bool(changed)])
            results.append(memberRouteJSON(vmID: vmID, routes: routes, changed: changed))
        }
        return (results, anyChanged)
    }

    func memberRouteJSON(vmID: String, routes: [StaticRoute], changed: Bool? = nil) -> JSONValue {
        var object: [String: JSONValue] = [
            "vm_id": .string(vmID),
            "routes": .array(routes.map(\.json)),
        ]
        if let changed {
            object["changed"] = .bool(changed)
        }
        return .object(object)
    }

    private func runMemberRoutes(vmID: String, routes: [StaticRoute]) throws -> Bool {
        let input = Data(MemberRoutes.guestInput(routes).utf8)
        let result = try HelperAgentClient.run(
            method: "agent.exec",
            params: .object([
                "cmd": .array(["/usr/bin/sudo", "-n", "/usr/local/lib/vzctl/member-routes"].map(JSONValue.string)),
                "stdin_b64": .string(input.base64EncodedString()),
                "timeout_ms": .number(30_000),
            ]),
            vmID: vmID,
            stateDirectory: stateDirectory
        )
        guard case let .object(values) = result,
              case let .number(exit)? = values["exit"]
        else {
            throw RouteApplyError.guest("member routes on \(vmID) returned invalid status")
        }
        guard exit == 0 else {
            let stderr = text(values["stderr"]).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RouteApplyError.guest("member routes on \(vmID) failed: \(stderr)")
        }
        return text(values["stdout"]).contains("changed=true")
    }

    private func text(_ value: JSONValue?) -> String {
        if case let .string(text)? = value { return text }
        return ""
    }
}
