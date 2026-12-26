import Darwin
import Foundation
import VzDaemonKit

extension SupervisorServer {
    func handleVMRPC(_ request: JSONRPCRequest) -> JSONRPCResponse? {
        switch request.method {
        case "vm.list":
            let records = stateLock.withLock {
                helpers.values.sorted { $0.vmID < $1.vmID }
            }
            return JSONRPCResponse(
                result: .array(records.map(\.json)),
                id: request.id ?? .null
            )
        case "vm.start":
            do {
                let params = try objectParams(request.params, context: "vm.start")
                let vmID = try requiredReconcileString("vm_id", from: params)
                let bundle = try requiredReconcileString("bundle", from: params)
                let mutation = try lockVMBundle(vmID)
                defer { mutation.reversed().forEach(ScopedDirectory.unlock) }
                let previous = stateLock.withLock { (helpers[vmID], helperProcesses[vmID]) }
                let lockURL = HelperStartupGate.lockURL(vmID: vmID, stateDirectory: stateDirectory)
                if let current = previous.0,
                   current.state == "starting" || current.state == "running",
                   Darwin.kill(pid_t(current.pid), 0) == 0 || errno == EPERM,
                   try HelperStartupGate.isClaimed(by: pid_t(current.pid), lockURL: lockURL)
                {
                    return JSONRPCResponse(result: current.json, id: request.id ?? .null)
                }
                try HelperStartupGate.waitForRelease(lockURL: lockURL, previousProcessAlive: {
                    if let process = previous.1 { return process.isRunning }
                    guard let pid = previous.0?.pid else { return false }
                    return Darwin.kill(pid_t(pid), 0) == 0 || errno == EPERM
                }, timeout: helperStartupTimeout)
                try checkStartBundle(bundle, vmID: vmID)
                try BundleDisks(bundle: URL(fileURLWithPath: bundle), stateDirectory: stateDirectory)
                    .requireUsable(vmID: vmID)
                let helperURL = URL(fileURLWithPath: CommandLine.arguments[0])
                    .deletingLastPathComponent()
                    .appendingPathComponent("vz-helper")
                guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
                    throw ReconcileRPCError.invalid("vz-helper not found at \(helperURL.path)")
                }
                let process = Process()
                process.executableURL = helperURL
                process.arguments = [
                    "run", "--vm-id", vmID, "--bundle", bundle,
                    "--supervisor-sock", socketPath,
                ]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.standardError
                process.terminationHandler = { [weak self] process in
                    self?.helperTerminated(process, vmID: vmID, bundle: bundle)
                }
                stateLock.withLock {
                    _ = helpers.removeValue(forKey: vmID)
                    _ = helperProcesses.removeValue(forKey: vmID)
                    _ = expectedHelperStops.remove(vmID)
                }
                try process.run()
                stateLock.withLock {
                    helperProcesses[vmID] = process
                    // A fast helper.hello may already have supplied a newer state.
                    if helpers[vmID]?.pid != Int(process.processIdentifier) {
                        helpers[vmID] = HelperRecord(
                            vmID: vmID, state: "starting", pid: Int(process.processIdentifier),
                            bundle: bundle, lastError: nil
                        )
                    }
                }
                let started: HelperRecord
                do {
                    try HelperStartupGate.waitForClaim(
                        process: process, lockURL: lockURL, timeout: helperStartupTimeout
                    )
                    started = try confirmedHelperStartRecord(process, vmID: vmID)
                } catch {
                    stateLock.withLock {
                        if helperProcesses[vmID] === process {
                            helpers[vmID] = HelperRecord(
                                vmID: vmID, state: "failed", pid: Int(process.processIdentifier),
                                bundle: bundle, lastError: String(describing: error)
                            )
                        }
                    }
                    if process.isRunning { process.terminate() }
                    throw error
                }
                let result = started.json
                emit(type: "vm.state", data: [
                    "vm_id": .string(vmID),
                    "state": .string(started.state),
                    "pid": .number(Double(process.processIdentifier)),
                    "bundle": .string(bundle),
                ])
                return JSONRPCResponse(result: result, id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "vm.stop":
            do {
                let params = try objectParams(request.params, context: "vm.stop")
                let vmID = try requiredReconcileString("vm_id", from: params)
                let force = optionalBool("force", from: params) ?? false
                try stateLock.withLock {
                    if let record = helpers[vmID], record.state == "starting" || record.state == "running" {
                        if try stopRecordedHelper(record, force: force) { return }
                    } else if let process = helperProcesses[vmID], process.isRunning {
                        expectedHelperStops.insert(vmID)
                        if force {
                            _ = Darwin.kill(process.processIdentifier, SIGKILL)
                        } else {
                            process.terminate()
                            return
                        }
                    }
                    helperProcesses.removeValue(forKey: vmID)
                    helpers.removeValue(forKey: vmID)
                }
                return JSONRPCResponse(
                    result: .object([
                        "vm_id": .string(vmID),
                        "state": .string("stopped"),
                        "force": .bool(force),
                    ]),
                    id: request.id ?? .null
                )
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "vm.purge":
            do {
                let params = try objectParams(request.params, context: "vm.purge")
                let vmID = try requiredReconcileString("vm_id", from: params)
                // Hard-kill + clear helper bookkeeping even if the process is already gone.
                let record = stateLock.withLock { helpers[vmID] }
                if let record, record.state == "starting" || record.state == "running" {
                    _ = stateLock.withLock { expectedHelperStops.insert(vmID) }
                    _ = record.signalHelper(SIGKILL)
                } else if let process = stateLock.withLock({ helperProcesses[vmID] }),
                          process.isRunning
                {
                    _ = stateLock.withLock { expectedHelperStops.insert(vmID) }
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                }
                stateLock.withLock {
                    helperProcesses.removeValue(forKey: vmID)
                    helpers.removeValue(forKey: vmID)
                }

                var cleanup = try cleanupPurgedVM(vmID)
                emit(type: "vm.purged", data: cleanup)
                cleanup["purged"] = .bool(true)
                return JSONRPCResponse(result: .object(cleanup), id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "vm.network.ensure":
            do {
                let params = try networkParams(request.params)
                let vmID = try requiredString("vm_id", from: params)
                let selection = try networkRegistry.ensureVMNetwork(
                    vmID: vmID,
                    requestedNetwork: try optionalString("network", from: params),
                    vmIsStopped: vmIsStopped(vmID)
                )
                if selection.created {
                    reconcileEdge(reason: "vm.network.ensure")
                    emit(type: "net.attached", data: [
                        "vm_id": .string(selection.attachment.vmID),
                        "network": .string(selection.attachment.networkName),
                        "ip": .string(selection.attachment.ip),
                        "automatic": .bool(selection.automatic),
                    ])
                }
                return JSONRPCResponse(result: selection.json, id: request.id ?? .null)
            } catch {
                return networkErrorResponse(error, request: request)
            }
        case "vm.exec":
            do {
                let params = try objectParams(request.params, context: "vm.exec")
                let vmID = try requiredReconcileString("vm_id", from: params)
                try requireRunningHelper(vmID: vmID)
                let timeoutSeconds = agentProxyTimeoutSeconds(from: params)
                let result = try HelperAgentClient.run(
                    method: "agent.exec",
                    params: request.params,
                    vmID: vmID,
                    stateDirectory: stateDirectory,
                    timeoutSeconds: timeoutSeconds
                )
                return JSONRPCResponse(result: result, id: request.id ?? .null)
            } catch {
                return routeErrorResponse(error, request: request)
            }
        case "vm.exec_tty":
            do {
                let params = try objectParams(request.params, context: "vm.exec_tty")
                let vmID = try requiredReconcileString("vm_id", from: params)
                try requireRunningHelper(vmID: vmID)
                let result = try HelperAgentClient.run(
                    method: "agent.exec_tty",
                    params: request.params,
                    vmID: vmID,
                    stateDirectory: stateDirectory,
                    timeoutSeconds: 60
                )
                return JSONRPCResponse(result: result, id: request.id ?? .null)
            } catch {
                return routeErrorResponse(error, request: request)
            }
        case let method where Self.proxiedAgentMethods.contains(method):
            do {
                let params = try objectParams(request.params, context: method)
                let vmID = try requiredReconcileString("vm_id", from: params)
                try requireRunningHelper(vmID: vmID)
                let helperMethod = "agent." + String(method.dropFirst("vm.agent.".count))
                let timeout = method == "vm.agent.ca_inject" ? 65
                    : method == "vm.agent.services.stream" ? 20
                    : 35
                let result = try HelperAgentClient.run(
                    method: helperMethod,
                    params: request.params,
                    vmID: vmID,
                    stateDirectory: stateDirectory,
                    timeoutSeconds: timeout
                )
                return JSONRPCResponse(result: result, id: request.id ?? .null)
            } catch {
                return routeErrorResponse(error, request: request)
            }
        case "vm.mount.list", "vm.mount.add", "vm.mount.remove", "vm.display.open":
            do {
                let params = try objectParams(request.params, context: request.method)
                let vmID = try requiredReconcileString("vm_id", from: params)
                let helper = try requireRunningHelper(vmID: vmID)
                if request.method == "vm.display.open", !helper.graphics {
                    throw RouteApplyError.unavailable("VM \(vmID) has no display. Enable graphics and restart the VM.")
                }
                let helperMethod = String(request.method.dropFirst("vm.".count))
                let result = try HelperAgentClient.run(
                    method: helperMethod,
                    params: request.params,
                    vmID: vmID,
                    stateDirectory: stateDirectory,
                    timeoutSeconds: 45
                )
                return JSONRPCResponse(result: result, id: request.id ?? .null)
            } catch {
                return routeErrorResponse(error, request: request)
            }
        case "helper.hello", "helper.state":
            guard let record = HelperRecord(params: request.params) else {
                return JSONRPCResponse(
                    error: JSONRPCError(code: -32602, message: "Invalid helper params"),
                    id: request.id ?? .null
                )
            }
            var reconnected: NetworkResilienceController?
            var changed = true
            let accepted = stateLock.withLock { () -> Bool in
                if let current = helperProcesses[record.vmID],
                   Int(current.processIdentifier) != record.pid {
                    return false
                }
                if let current = helpers[record.vmID],
                   current.pid != record.pid, current.identity?.isAlive == true {
                    return false
                }
                if helpers[record.vmID] == nil, record.state == "running" {
                    reconnected = networkResilience
                }
                // Helpers repeat their state every few seconds as a sign of life.
                changed = helpers[record.vmID].map { !$0.reports(sameAs: record) } ?? true
                helpers[record.vmID] = record
                return true
            }
            guard accepted else {
                return JSONRPCResponse(result: .object(["ok": .bool(false)]), id: request.id ?? .null)
            }
            reconnected?.guestDidReconnect()
            if changed {
                emit(type: "vm.state", data: [
                    "vm_id": .string(record.vmID),
                    "state": .string(record.state),
                    "pid": .number(Double(record.pid)),
                    "bundle": .string(record.bundle),
                    "graphics": .bool(record.graphics),
                    "last_error": record.lastError.map(JSONValue.string) ?? .null,
                ])
            }
            return JSONRPCResponse(
                result: .object(["ok": .bool(true)]),
                id: request.id ?? .null
            )
        case "helper.networks":
            do {
                let params = try objectParams(request.params, context: "helper.networks")
                let vmID = try requiredReconcileString("vm_id", from: params)
                let attachments = try networkRegistry.serializedAttachments(for: vmID)
                return JSONRPCResponse(
                    result: .object([
                        "vm_id": .string(vmID),
                        "attachments": .array(attachments.map(\.json)),
                    ]),
                    id: request.id ?? .null
                )
            } catch {
                return networkErrorResponse(error, request: request)
            }
        case "vm.clock_corrected":
            guard case let .object(params)? = request.params,
                  case .string? = params["vm_id"],
                  case .string? = params["reason"],
                  case .number? = params["observed_guest_unix_ms"],
                  case .number? = params["offset_ms"],
                  params["action"] == .string("stepped")
            else {
                return JSONRPCResponse(
                    error: JSONRPCError(code: -32602, message: "Invalid clock event params"),
                    id: request.id ?? .null
                )
            }
            emit(type: "vm.clock_corrected", data: params)
            return JSONRPCResponse(
                result: .object(["ok": .bool(true)]),
                id: request.id ?? .null
            )
        default: return nil
        }
    }
}

extension SupervisorServer {
    /// Caller holds stateLock from record selection through signal and bookkeeping.
    func stopRecordedHelper(_ record: HelperRecord, force: Bool) throws -> Bool {
        let id = record.vmID
        let result = record.signalHelper(force ? SIGKILL : SIGTERM)
        guard result != ESRCH else { return false }
        guard result == 0 else { throw SupervisorError.system("stop helper \(id)", result) }
        expectedHelperStops.insert(id)
        // A tracked child's termination handler clears its record and emits vm.state.
        if force || helperProcesses[id] == nil {
            helperProcesses.removeValue(forKey: id)
            helpers.removeValue(forKey: id)
        }
        return true
    }

    func cleanupPurgedVM(_ vmID: String) throws -> [String: JSONValue] {
        let detached = try networkRegistry.detachAll(vmID: vmID, vmIsStopped: true)
        let portsRemoved = try database.deletePortForwards(vmID: vmID)
        try reconcileEdgeThrowing(reason: "vm.purge")
        return ["vm_id": .string(vmID), "detached_networks": .array(detached.map(JSONValue.string)),
                "ports_removed": .number(Double(portsRemoved))]
    }

    func confirmedHelperStartRecord(_ process: Process, vmID: String) throws -> HelperRecord {
        try stateLock.withLock {
            guard helperProcesses[vmID] === process, process.isRunning,
                  let record = helpers[vmID], record.pid == Int(process.processIdentifier),
                  record.state == "starting" || record.state == "running" else {
                throw HelperStartupGate.StartupError(
                    helpers[vmID]?.lastError ?? "new helper stopped or failed during startup"
                )
            }
            return record
        }
    }

    func helperTerminated(_ process: Process, vmID: String, bundle: String) {
        let termination = stateLock.withLock { () -> (String, String?)? in
            // A delayed completion from an old generation must never clear a
            // new helper's process, record or expected-stop marker.
            guard helperProcesses[vmID] === process else { return nil }
            helperProcesses.removeValue(forKey: vmID)
            let expected = expectedHelperStops.remove(vmID) != nil
            let state = Self.helperTerminationState(expected: expected, status: process.terminationStatus)
            if state == "stopped" {
                helpers.removeValue(forKey: vmID)
                return (state, nil)
            }
            if helpers[vmID]?.state == "failed" {
                return (state, helpers[vmID]?.lastError)
            }
            let message = Self.helperTerminationMessage(
                status: process.terminationStatus, reason: process.terminationReason
            )
            helpers[vmID] = HelperRecord(
                vmID: vmID, state: "failed", pid: Int(process.processIdentifier),
                bundle: bundle, lastError: message
            )
            return (state, message)
        }
        guard let termination else { return }
        emit(type: "vm.state", data: [
            "vm_id": .string(vmID), "state": .string(termination.0),
            "pid": .number(Double(process.processIdentifier)), "bundle": .string(bundle),
            "last_error": termination.1.map(JSONValue.string) ?? .null,
        ])
    }
}

struct HelperRecord: Sendable {
    let vmID: String
    let state: String
    let pid: Int
    let bundle: String
    let graphics: Bool
    let lastError: String?
    let updatedAt: String
    /// Captured while the helper is known alive (spawn / helper.hello / state);
    /// nil when the pid was already gone. Guards signals against PID reuse.
    let identity: ProcessIdentity?

    init(
        vmID: String, state: String, pid: Int, bundle: String, lastError: String?,
        identity: ProcessIdentity?? = .none, graphics: Bool = false
    ) {
        self.vmID = vmID
        self.state = state
        self.pid = pid
        self.bundle = bundle
        self.graphics = graphics
        self.lastError = lastError
        updatedAt = ISO8601DateFormatter().string(from: Date())
        switch identity {
        case let .some(value): self.identity = value
        case .none: self.identity = pid_t(exactly: pid).flatMap { ProcessIdentity.current(pid: $0) }
        }
    }

    /// True when `other` says nothing new to clients.
    func reports(sameAs other: Self) -> Bool {
        state == other.state && pid == other.pid && bundle == other.bundle
            && graphics == other.graphics && lastError == other.lastError
    }

    /// Signals the recorded helper only if its pid still names the same process.
    /// Returns 0 or an errno (`ESRCH` when gone or reused).
    func signalHelper(_ signal: Int32) -> Int32 {
        guard let identity else { return ESRCH }
        return identity.signal(signal)
    }

    init?(params: JSONValue?) {
        guard case let .object(values) = params,
              case let .string(vmID)? = values["vm_id"],
              case let .string(state)? = values["state"],
              let pid = values["pid"]?.intValue,
              case let .string(bundle)? = values["bundle"],
              !vmID.isEmpty,
              !bundle.isEmpty,
              pid >= 1,
              ["starting", "running", "stopped", "failed"].contains(state)
        else {
            return nil
        }
        let lastError: String?
        if case let .string(error)? = values["error"], !error.isEmpty {
            lastError = error
        } else {
            lastError = nil
        }
        self.init(
            vmID: vmID,
            state: state,
            pid: pid,
            bundle: bundle,
            lastError: lastError,
            graphics: values["graphics"] == .bool(true)
        )
    }

    var json: JSONValue {
        .object([
            "vm_id": .string(vmID),
            "state": .string(state),
            "pid": .number(Double(pid)),
            "helper_start_us": identity.map { .number(Double($0.startMicroseconds)) } ?? .null,
            "bundle": .string(bundle),
            "graphics": .bool(graphics),
            "last_error": lastError.map(JSONValue.string) ?? .null,
            "updated_at": .string(updatedAt),
        ])
    }
}
