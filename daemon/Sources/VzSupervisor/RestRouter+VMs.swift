import Foundation
import VzDaemonKit

/// VM routes (`/v1/vms/...`): lifecycle, mounts and systemd units.
extension RestRouter {
    // MARK: - VMs

    func routeVMs(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        if rest.count == 1 {
            if method == "GET" {
                // Prefer worker list (merges bundles); fall back to runtime RPC.
                if let listed = try? workerJSON(["vm", "list", "--format", "json"]) {
                    return listed
                }
                return try rpcOK("vm.list")
            }
            if method == "POST" {
                return try createVM(request)
            }
        }
        guard rest.count >= 2 else { throw RestRouteError(404, .notFound, "vm route") }
        let vmId = rest[1]

        if method == "DELETE", rest.count == 2 || (rest.count == 3 && rest[2] == "instance") {
            var args = ["vm", "delete", vmId, "--format", "json"]
            if rest.count == 3 {
                guard let instanceID = request.query["instance_id"], !instanceID.isEmpty,
                      !instanceID.hasPrefix("-"), !instanceID.contains(where: \.isWhitespace),
                      !instanceID.contains("\0") else {
                    throw RestRouteError(400, .badRequest, "valid instance_id required")
                }
                args += ["--instance-id", instanceID]
            } else if request.query["instance_id"] != nil {
                // Never silently downgrade a conditional delete to a name-only purge.
                throw RestRouteError(400, .badRequest, "instance_id requires the /instance route")
            }
            if request.query["force"] == "1" || request.query["force"] == "true" {
                args.append("--force")
            }
            return try workerJSON(args)
        }

        if rest.count == 2 {
            switch method {
            case "GET":
                return try workerJSON(["vm", "inspect", vmId, "--format", "json"])
            case "PATCH":
                return try modifyVM(vmId: vmId, request: request)
            default:
                break
            }
        }

        if rest.count == 3 {
            switch (rest[2], method) {
            case ("delete-for-replacement", "POST"), ("stop-for-replacement", "POST"):
                guard let body = try? bodyObject(request), let instanceID = optionalString(body["instance_id"]),
                      !instanceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw RestRouteError(400, .badRequest, "instance_id required")
                }
                guard let server else { throw RestRouteError(503, .failedPrecondition, "supervisor unavailable") }
                if rest[2] == "stop-for-replacement" {
                    guard case let .number(rawPID)? = body["pid"], let pid = pid_t(exactly: rawPID), pid > 0,
                          case let .number(rawStart)? = body["helper_start_us"],
                          let start = UInt64(exactly: rawStart), start > 0 else {
                        throw RestRouteError(400, .badRequest, "pid and helper_start_us required")
                    }
                    return try server.stopForReplacement(vmID: vmId, instanceID: instanceID,
                                                         helper: ProcessIdentity(pid: pid, startMicroseconds: start))
                }
                return try server.deleteForReplacement(vmID: vmId, instanceID: instanceID)
            case ("check-replacement", "POST"):
                return try createVM(request, checking: vmId)
            case ("display", "POST"):
                return try rpcOK("vm.display.open", params: .object(["vm_id": .string(vmId)]))
            case ("start", "POST"):
                return try workerJSON(["vm", "start", vmId, "--format", "json"])
            case ("stop", "POST"):
                return try workerJSON(["vm", "stop", vmId, "--format", "json"])
            case ("restart", "POST"):
                return try workerJSON(["vm", "restart", vmId, "--format", "json"])
            case ("stats", "GET"):
                return try rpcOK(
                    "vm.agent.stats",
                    params: .object(["vm_id": .string(vmId)])
                )
            case ("guest-services", "GET"):
                return try rpcOK(
                    "vm.agent.services.list",
                    params: .object(["vm_id": .string(vmId)])
                )
            case ("mounts", "GET"):
                return try workerJSON(["vm", "mounts", vmId, "--format", "json"])
            case ("mounts", "POST"):
                return try addMount(vmId: vmId, request: request)
            default:
                break
            }
        }

        if rest.count == 4, rest[2] == "logs", rest[3] == "serial", method == "GET" {
            return try workerJSON(["vm", "logs", vmId, "--source", "serial", "--tail", "400", "--format", "json"])
        }

        if rest.count == 4, rest[2] == "mounts", method == "DELETE" {
            return try workerJSON([
                "vm", "unmount", vmId, "--tag", rest[3], "--format", "json",
            ])
        }

        if rest.count >= 5, rest[2] == "guest-services" {
            return try proxyGuestService(
                vmId: vmId,
                name: rest[3],
                method: method,
                rest: Array(rest.dropFirst(4)),
                request: request
            )
        }

        if let response = try routeSystemd(
            vmId: vmId,
            method: method,
            rest: Array(rest.dropFirst(2)),
            request: request
        ) {
            return response
        }

        throw RestRouteError(404, .notFound, "vm sub-route")
    }

    func routeSystemd(
        vmId: String,
        method: String,
        rest: [String],
        request: RestHTTPRequest
    ) throws -> RestHTTPResponse? {
        guard let first = rest.first, first == "systemd" else { return nil }
        if rest.count == 1, method == "GET" {
            return try rpcOK(
                "vm.agent.systemd.status",
                params: .object(["vm_id": .string(vmId)])
            )
        }
        guard rest.count >= 2, rest[1] == "units" else { return nil }
        if rest.count == 2, method == "GET" {
            var params: [String: JSONValue] = ["vm_id": .string(vmId)]
            if let unitType = request.query["type"], !unitType.isEmpty {
                params["type"] = .string(unitType)
            }
            if request.query["all"] == "1" || request.query["all"] == "true" {
                params["all"] = .bool(true)
            }
            return try rpcOK("vm.agent.systemd.list", params: .object(params))
        }
        guard rest.count >= 3 else { return nil }
        let unit = rest[2]
        if rest.count == 3, method == "GET" {
            return try rpcOK(
                "vm.agent.systemd.show",
                params: .object([
                    "vm_id": .string(vmId),
                    "unit": .string(unit),
                ])
            )
        }
        if rest.count == 4, method == "POST", ["start", "stop", "restart"].contains(rest[3]) {
            return try rpcOK(
                "vm.agent.systemd.control",
                params: .object([
                    "vm_id": .string(vmId),
                    "unit": .string(unit),
                    "action": .string(rest[3]),
                ])
            )
        }
        return nil
    }

    func createVM(_ request: RestHTTPRequest, checking: String? = nil) throws -> RestHTTPResponse {
        let obj = try bodyObject(request)
        guard case let .string(id)? = obj["id"], !id.isEmpty else {
            throw RestRouteError(400, .badRequest, "id required")
        }
        guard case let .string(from)? = obj["from"], !from.isEmpty else {
            throw RestRouteError(400, .badRequest, "from required")
        }
        guard checking == nil || checking == id else { throw RestRouteError(400, .badRequest, "VM ID mismatch") }
        var args = ["vm", checking == nil ? "create" : "check-create", id, "--from", from, "--format", "json"]
        var stdin: Data?
        if let disk = try wholeNumber("diskGib", in: obj) ?? wholeNumber("dataDiskGib", in: obj) {
            args += ["--disk", String(disk)]
        }
        if let cpus = try wholeNumber("cpus", in: obj) {
            args += ["--cpus", String(cpus)]
        }
        if case let .string(memory)? = obj["memory"] {
            args += ["--memory", memory]
        }
        if try graphicsFlag(obj) == true { args.append("--graphics") }
        if case let .string(network)? = obj["network"] {
            args += ["--network", network]
        }
        if case let .string(project)? = obj["project"] {
            args += ["--project", project]
        }
        if case let .string(password)? = obj["rootPassword"] {
            // Never put the password into argv (visible in `ps`).
            args += ["--root-password-stdin"]
            stdin = Data(password.utf8)
        }
        if case let .array(roles)? = obj["roles"] {
            for role in roles {
                if case let .string(r) = role { args += ["--role", r] }
            }
        }
        return try workerJSON(args, stdin: stdin)
    }

    func modifyVM(vmId: String, request: RestHTTPRequest) throws -> RestHTTPResponse {
        let obj = try bodyObject(request)
        var args = ["vm", "modify", vmId, "--format", "json"]
        if let cpus = try wholeNumber("cpus", in: obj) {
            args += ["--cpus", String(cpus)]
        }
        if case let .string(memory)? = obj["memory"] {
            args += ["--memory", memory]
        }
        if let graphics = try graphicsFlag(obj) {
            args += ["--graphics", graphics ? "on" : "off"]
        }
        return try workerJSON(args)
    }

    private func graphicsFlag(_ body: [String: JSONValue]) throws -> Bool? {
        guard let value = body["graphics"] else { return nil }
        guard case let .bool(enabled) = value else {
            throw RestRouteError(400, .badRequest, "graphics must be a boolean")
        }
        return enabled
    }

    func addMount(vmId: String, request: RestHTTPRequest) throws -> RestHTTPResponse {
        let obj = try bodyObject(request)
        guard case let .string(source)? = obj["source"],
              case let .string(target)? = obj["target"]
        else {
            throw RestRouteError(400, .badRequest, "source and target required")
        }
        var args = [
            "vm", "mount", vmId, "--source", source, "--target", target, "--format", "json",
        ]
        if case let .string(tag)? = obj["tag"] { args += ["--tag", tag] }
        if optionalBool(obj["readOnly"]) == true { args.append("--ro") }
        return try workerJSON(args)
    }
}
