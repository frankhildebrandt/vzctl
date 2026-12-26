import Testing
import Foundation
import VzDaemonKit
@testable import VzSupervisor

@Test func supervisorRoutesCAInjectToHelpers() {
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.ca_inject"))
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.stats"))
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.services.list"))
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.services.http"))
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.services.stream"))
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.systemd.status"))
    #expect(SupervisorServer.proxiedAgentMethods.contains("vm.agent.systemd.list"))
}

@Test func failedHelperStateIsVisibleWithConcreteError() throws {
    let state = URL(
        fileURLWithPath: "/tmp/vzsup-\(String(UUID().uuidString.prefix(8)))",
        isDirectory: true
    )
    defer { try? FileManager.default.removeItem(at: state) }
    let server = try SupervisorServer(stateDirectory: state)
    defer { server.stop() }

    let report = server.dispatchRPC(
        method: "helper.state",
        params: .object([
            "vm_id": .string("monitos/monitos-main"),
            "state": .string("failed"),
            "pid": .number(42),
            "bundle": .string("/tmp/bundle"),
            "error": .string("console socket path is too long"),
        ])
    )
    #expect(report.error == nil)

    let listed = server.dispatchRPC(method: "vm.list")
    guard case let .array(records)? = listed.result,
          case let .object(record)? = records.first
    else {
        Issue.record("expected one vm.list record")
        return
    }
    #expect(record["state"] == .string("failed"))
    #expect(record["last_error"] == .string("console socket path is too long"))
}

@Test func incompleteJournalErrorNamesTheApplyRecoveryCommands() throws {
    let state = URL(
        fileURLWithPath: "/tmp/vzsup-\(String(UUID().uuidString.prefix(8)))",
        isDirectory: true
    )
    defer { try? FileManager.default.removeItem(at: state) }
    let server = try SupervisorServer(stateDirectory: state)
    defer { server.stop() }
    let params: JSONValue = .object([
        "stack_id": .string("monitos:monitos"),
        "holder": .string("test:42"),
        "desired_hash": .string("abc"),
        "mode": .string("up"),
    ])

    let started = server.dispatchRPC(method: "stack.begin", params: params)
    let id = try #require(started.result?.objectFields?["id"]?.stringValue)
    let blocked = server.dispatchRPC(method: "stack.begin", params: params)

    #expect(blocked.error?.code == 5)
    #expect(blocked.error?.message.contains("vzctl apply --resume --journal-id \(id)") == true)
    #expect(blocked.error?.message.contains("vzctl apply --abort --journal-id \(id)") == true)
    #expect(blocked.error?.message.contains("down --purge") == false)
    let changed = server.dispatchRPC(method: "stack.begin", params: .object([
        "stack_id": .string("monitos:monitos"), "holder": .string("test:42"),
        "desired_hash": .string("changed"), "mode": .string("resume"), "expected_journal_id": .string(id),
    ]))
    #expect(changed.error?.code == 5)
    #expect(changed.error?.message.contains("desired config changed") == true)
    #expect(changed.error?.message.contains("vzctl apply --abort --journal-id \(id)") == true)
}

@Test func incompletePurgeJournalWarnsAndOnlySuggestsTheStoredID() {
    func message(_ payload: String, resumable: Bool = true, id: String = "journal-7") -> String {
        let journal = JournalRecord(
            id: id, stackID: "demo:demo", generation: 1, step: "stop_helpers", status: "failed",
            payload: payload, error: "interrupted", createdAt: "", updatedAt: ""
        )
        return SupervisorServer.incompleteJournalMessage(journal, resumable: resumable)
    }
    let purge = #"{"mode":"down","purge":true}"#
    let hint = message(purge)
    #expect(hint.hasPrefix("incomplete journal journal-7 at stop_helpers"))
    #expect(hint.contains("down --purge permanently deletes VMs and their disks"))
    #expect(hint.contains("vzctl apply --resume --journal-id journal-7"))
    #expect(hint.contains("vzctl apply --abort --journal-id journal-7"))
    let changed = message(purge, resumable: false)
    #expect(changed.contains("down --purge"))
    #expect(!changed.contains("--resume"))
    #expect(changed.contains("vzctl apply --abort --journal-id journal-7"))
    #expect(!message(#"{"mode":"down","purge":false}"#).contains("WARNING"))
    #expect(message(#"{"mode":"down"}"#).contains("unknown purge flag"))
    #expect(!message(purge, id: "bad;id").contains("vzctl apply"))
}

@Test func unexpectedHelperTerminationHasImmediateDiagnostic() {
    #expect(
        SupervisorServer.helperTerminationMessage(status: 1, reason: .exit)
            == "helper exited with status 1 before reporting an error"
    )
    #expect(
        SupervisorServer.helperTerminationMessage(status: 9, reason: .uncaughtSignal)
            == "helper terminated by signal 9 before reporting an error"
    )
}

@Test func expectedHelperTerminationIsReportedAsStopped() {
    #expect(SupervisorServer.helperTerminationState(expected: true, status: 9) == "stopped")
    #expect(SupervisorServer.helperTerminationState(expected: false, status: 0) == "stopped")
    #expect(SupervisorServer.helperTerminationState(expected: false, status: 1) == "failed")
}
