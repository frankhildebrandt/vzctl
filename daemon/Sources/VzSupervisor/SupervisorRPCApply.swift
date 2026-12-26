import Darwin
import Foundation
import VzDaemonKit

extension SupervisorServer {
    /// Older clients omit the ID. Never treat a malformed ID as absent.
    private func expectedJournalID(from params: [String: JSONValue], required: Bool) throws -> String? {
        guard let value = params["expected_journal_id"] else {
            if required { throw ReconcileRPCError.invalid("missing expected_journal_id") }
            return nil
        }
        guard case let .string(id) = value, JournalRecord.isValidID(id) else {
            throw ReconcileRPCError.invalid("invalid expected_journal_id")
        }
        return id
    }

    func handleApplyRPC(_ request: JSONRPCRequest) -> JSONRPCResponse? {
        switch request.method {
        case "stacks.list":
            do {
                let rows = try database.listStacks().map(\.json)
                return JSONRPCResponse(
                    result: .object(["stacks": .array(rows)]),
                    id: request.id ?? .null
                )
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.register":
            do {
                let params = try objectParams(request.params, context: "stack.register")
                let path = try requiredReconcileString("path", from: params)
                guard path.hasPrefix("/") else { throw ReconcileRPCError.invalid("path must be absolute") }
                let name = optionalReconcileString("name", from: params) ?? URL(fileURLWithPath: path).lastPathComponent
                let (record, added) = try database.registerStack(path: path, name: name)
                if added { stackRegistryChanged(record.id, change: "registered") }
                return JSONRPCResponse(result: record.json, id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.inspect":
            do {
                let params = try objectParams(request.params, context: "stack.inspect")
                let stackID = try requiredReconcileString("stack_id", from: params)
                let state = try database.stackState(stackID: stackID)
                return JSONRPCResponse(result: state.json, id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.begin", "stack.journal.resume":
            do {
                let params = try objectParams(request.params, context: request.method)
                let stackID = try requiredReconcileString("stack_id", from: params)
                let holder = try requiredReconcileString("holder", from: params)
                let desiredHash = try requiredReconcileString("desired_hash", from: params)
                let mode = try requiredReconcileString("mode", from: params)
                guard ["up", "apply", "down", "resume"].contains(mode) else {
                    throw ReconcileRPCError.invalid("invalid reconcile mode")
                }
                let expectedJournalID = try expectedJournalID(from: params, required: request.method == "stack.journal.resume")
                guard expectedJournalID == nil || mode == "resume" else {
                    throw ReconcileRPCError.invalid("expected_journal_id requires resume")
                }
                let purge = optionalBool("purge", from: params) ?? false
                var fields: [String: JSONValue] = [
                    "desired_hash": .string(desiredHash),
                    "mode": .string(mode),
                    "purge": .bool(purge),
                ]
                if let plan = params["purge_plan"] {
                    // Store only digests. A resume reuses the original payload.
                    guard mode == "down", purge,
                          case let .object(binding) = plan, binding.count == 2,
                          case let .string(scope)? = binding["scope"],
                          scope.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                          case let .array(targets)? = binding["targets"],
                          targets.allSatisfy({ value in
                              guard case let .string(id) = value else { return false }
                              return id.wholeMatch(of: /[0-9a-f]{64}/) != nil
                          }) else {
                        throw ReconcileRPCError.invalid("invalid purge_plan")
                    }
                    fields["purge_plan"] = plan
                }
                let payload = try jsonString(fields)
                let journal = try database.beginApply(
                    stackID: stackID,
                    holder: holder,
                    desiredHash: desiredHash,
                    payload: payload,
                    resume: mode == "resume",
                    expectedJournalID: expectedJournalID
                )
                let common: [String: JSONValue] = [
                    "invocation_id": .string(journal.id),
                    "mode": .string(mode),
                    "stack_id": .string(stackID),
                    "generation": .number(Double(journal.generation)),
                ]
                emit(type: "apply.started", data: common)
                return JSONRPCResponse(result: journal.json, id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.heartbeat":
            do {
                let params = try objectParams(request.params, context: "stack.heartbeat")
                try database.heartbeatApply(
                    id: try requiredReconcileString("id", from: params),
                    stackID: try requiredReconcileString("stack_id", from: params),
                    holder: try requiredReconcileString("holder", from: params)
                )
                return JSONRPCResponse(result: .object(["renewed": .bool(true)]), id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.step":
            do {
                let params = try objectParams(request.params, context: "stack.step")
                let requestedStatus = try requiredReconcileString("status", from: params)
                guard ["running", "completed", "failed"].contains(requestedStatus) else {
                    throw ReconcileRPCError.invalid("invalid journal step status")
                }
                let journal = try database.advanceApply(
                    id: try requiredReconcileString("id", from: params),
                    stackID: try requiredReconcileString("stack_id", from: params),
                    holder: try requiredReconcileString("holder", from: params),
                    step: try requiredReconcileString("step", from: params),
                    status: requestedStatus == "completed" ? "running" : requestedStatus,
                    error: optionalReconcileString("error", from: params)
                )
                emit(type: "apply.step", data: [
                    "invocation_id": .string(journal.id),
                    "stack_id": .string(journal.stackID),
                    "step": .string(journal.step),
                    "status": .string(requestedStatus == "completed" ? "done" : journal.status),
                    "error": journal.error.map(JSONValue.string) ?? .null,
                ])
                if requestedStatus == "failed" {
                    emit(type: "apply.failed", data: [
                        "invocation_id": .string(journal.id),
                        "stack_id": .string(journal.stackID),
                        "mode": .string(journal.operationMode ?? "apply"),
                        "step": .string(journal.step),
                        "exit_code": .number(24),
                        "error": journal.error.map(JSONValue.string) ?? .string("step_failed"),
                    ])
                }
                return JSONRPCResponse(result: journal.json, id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.finish":
            do {
                let params = try objectParams(request.params, context: "stack.finish")
                let id = try requiredReconcileString("id", from: params)
                let stackID = try requiredReconcileString("stack_id", from: params)
                let holder = try requiredReconcileString("holder", from: params)
                let operationMode = try database.stackState(stackID: stackID)
                    .journal?.operationMode ?? "apply"
                guard let resources = params["resources"] else {
                    throw ReconcileRPCError.invalid("missing resources")
                }
                try database.finishApply(
                    id: id,
                    stackID: stackID,
                    holder: holder,
                    resourcesJSON: try jsonString(resources)
                )
                emit(type: "apply.finished", data: [
                    "invocation_id": .string(id),
                    "mode": .string(operationMode),
                    "stack_id": .string(stackID),
                    "exit_code": .number(0),
                ])
                return JSONRPCResponse(
                    result: .object(["ok": .bool(true), "id": .string(id)]),
                    id: request.id ?? .null
                )
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        case "stack.abort", "stack.journal.abort":
            do {
                let params = try objectParams(request.params, context: request.method)
                let stackID = try requiredReconcileString("stack_id", from: params)
                let holder = try requiredReconcileString("holder", from: params)
                let expectedJournalID = try expectedJournalID(from: params, required: request.method == "stack.journal.abort")
                let journal = try database.abortApply(
                    stackID: stackID,
                    holder: holder,
                    reason: optionalReconcileString("reason", from: params),
                    expectedJournalID: expectedJournalID
                )
                emit(type: "apply.finished", data: [
                    "invocation_id": .string(journal.id),
                    "mode": .string("abort"),
                    "stack_id": .string(stackID),
                    "exit_code": .number(0),
                ])
                return JSONRPCResponse(result: journal.json, id: request.id ?? .null)
            } catch {
                return reconcileErrorResponse(error, request: request)
            }
        default: return nil
        }
    }
}

extension StackStateRecord {
    var json: JSONValue {
        .object([
            "resources": .array(resources.map(\.json)),
            "journal": journal.map(\.json) ?? .null,
            "lease": lease.map(\.json) ?? .null,
        ])
    }
}

extension StackResourceRecord {
    var json: JSONValue {
        .object([
            "kind": .string(kind),
            "name": .string(name),
            "labels": .object(labels.mapValues(JSONValue.string)),
            "state": .string(state),
        ])
    }
}

extension JournalRecord {
    var json: JSONValue {
        .object([
            "id": .string(id),
            "stack_id": .string(stackID),
            "generation": .number(Double(generation)),
            "step": .string(step),
            "status": .string(status),
            "payload": .string(payload),
            "error": error.map(JSONValue.string) ?? .null,
            "created_at": .string(createdAt),
            "updated_at": .string(updatedAt),
        ])
    }
}

extension LeaseRecord {
    var json: JSONValue {
        .object([
            "holder": .string(holder),
            "expires_at": .string(expiresAtText),
        ])
    }
}
