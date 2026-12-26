import Darwin
import Foundation
import VzDaemonKit

extension SupervisorServer {
    /// Rust create/delete, Apply and manifest writers use this same persistent inode.
    /// The namespace also protects flat bundles against a nested project/VM create.
    func lockVMBundle(_ id: String) throws -> [FileHandle] {
        let parts = id.components(separatedBy: "/")
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,62}/) != nil }) else {
            throw RestRouteError(400, .badRequest, "invalid VM ID")
        }
        let locks = try ScopedDirectory(root: stateDirectory).directory("vm-locks", create: true)
        var held: [FileHandle] = []
        do {
            if parts.count == 2 { held.append(try locks.lock(parts[0] + ".lock", shared: true)) }
            held.append(try locks.lock(parts.joined(separator: "%2F") + ".lock"))
            return held
        } catch {
            held.reversed().forEach(ScopedDirectory.unlock)
            guard error as? SettingsError == .busy else { throw error }
            throw RestRouteError(409, .conflict, "VM bundle mutation in progress for \(id)")
        }
    }

    /// vm.start also serves external helper bundles. Inside the managed tree the
    /// requested ID must designate the actual bundle (including on case-insensitive APFS).
    func checkStartBundle(_ path: String, vmID: String) throws {
        let bundle = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let actual = try canonicalPath(bundle)
        let vms = stateDirectory.appendingPathComponent("vms")
        guard FileManager.default.fileExists(atPath: vms.path) else { return }
        let root = try canonicalPath(vms) + "/"
        guard actual.hasPrefix(root) else { return }
        guard actual == root + vmID else {
            throw ReconcileRPCError.invalid("VM ID does not match bundle path")
        }
        let data = try Data(contentsOf: bundle.appendingPathComponent("vm.json"))
        let manifest = try JSONDecoder().decode([String: JSONValue].self, from: data)
        // Older manifests use their directory as the VM ID.
        guard manifest["vm_id"] == nil || manifest["vm_id"] == .string(vmID) else {
            throw ReconcileRPCError.invalid("VM ID does not match bundle manifest")
        }
    }

    private func canonicalPath(_ url: URL) throws -> String {
        guard let path = try url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else {
            throw ReconcileRPCError.invalid("cannot resolve VM bundle path")
        }
        return path
    }

    /// Caller holds the VM bundle lock until its mutation completes.
    private func replacementBundle(vmID: String, instanceID: String) throws -> URL {
        let vms = stateDirectory.appendingPathComponent("vms")
        let bundle = vms.appendingPathComponent(vmID)
        // Open every component beneath the state directory without following links.
        var directory = try ScopedDirectory(root: stateDirectory)
        let manifest: [String: JSONValue]
        do {
            for part in ["vms"] + vmID.components(separatedBy: "/") {
                directory = try directory.directory(part, create: false)
            }
            guard try canonicalPath(bundle) == canonicalPath(vms) + "/" + vmID else {
                throw ReconcileRPCError.invalid("VM ID does not match bundle path")
            }
            manifest = try JSONDecoder().decode([String: JSONValue].self, from: Data(try directory.read("vm.json").utf8))
        } catch {
            throw RestRouteError(409, .conflict, "cannot verify VM bundle for \(vmID)")
        }
        guard manifest["managed-by"] == .string("vzctl"),
              manifest["vm_id"] == nil || manifest["vm_id"] == .string(vmID),
              case let .object(identity)? = manifest["identity"], identity["instance_id"] == .string(instanceID) else {
            throw RestRouteError(409, .conflict, "VM bundle identity changed or missing")
        }
        if !vmID.contains("/") {
            // Older clients could place a project VM inside a flat VM's directory.
            let children = try FileManager.default.contentsOfDirectory(at: bundle, includingPropertiesForKeys: nil)
            guard !children.contains(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("vm.json").path) }) else {
                throw RestRouteError(409, .conflict, "bundle contains another VM")
            }
        }
        return bundle
    }

    func stopForReplacement(vmID: String, instanceID: String, helper: ProcessIdentity) throws -> RestHTTPResponse {
        let mutation = try lockVMBundle(vmID)
        defer { mutation.reversed().forEach(ScopedDirectory.unlock) }
        let bundle = try replacementBundle(vmID: vmID, instanceID: instanceID)
        let bundlePath = try canonicalPath(bundle)
        let lockURL = HelperStartupGate.lockURL(vmID: vmID, stateDirectory: stateDirectory)
        try stateLock.withLock {
            guard let record = helpers[vmID], record.state == "running", record.identity == helper,
                  (try? canonicalPath(URL(fileURLWithPath: record.bundle))) == bundlePath,
                  try HelperStartupGate.isClaimed(by: helper.pid, lockURL: lockURL) else {
                throw RestRouteError(409, .conflict, "running helper changed or missing for \(vmID)")
            }
            guard try stopRecordedHelper(record, force: false) else {
                throw RestRouteError(409, .conflict, "helper exited before stop for \(vmID)")
            }
        }
        return try RestHTTPResponse.jsonValue(200, .object([
            "apiVersion": .string("vzctl.dev/v1"), "command": .string("vm.stop-for-replacement"),
            "status": .string("ok"), "exit_code": .number(0),
            "vm": .object(["id": .string(vmID), "state": .string("stopping"), "pid": .number(Double(helper.pid)),
                           "helper_start_us": .number(Double(helper.startMicroseconds))]),
            "identity": .object(["instance_id": .string(instanceID)]),
        ]))
    }

    func deleteForReplacement(vmID: String, instanceID: String) throws -> RestHTTPResponse {
        let mutation = try lockVMBundle(vmID)
        defer { mutation.reversed().forEach(ScopedDirectory.unlock) }
        let helpersDir = try ScopedDirectory(root: stateDirectory).directory("helpers", create: true)
        let helperLock: FileHandle
        do {
            helperLock = try helpersDir.lock(StateFileName.component(vmID) + ".lock")
        } catch SettingsError.busy {
            throw RestRouteError(409, .conflict, "helper still owns \(vmID)")
        }
        defer { ScopedDirectory.unlock(helperLock) }

        let stopped = stateLock.withLock {
            guard helperProcesses[vmID]?.isRunning != true else { return false }
            guard let record = helpers[vmID] else { return true }
            guard record.state == "stopped", let pid = pid_t(exactly: record.pid), pid > 0 else { return false }
            return Darwin.kill(pid, 0) < 0 && errno == ESRCH
        }
        guard stopped else { throw RestRouteError(409, .conflict, "VM is not confirmed stopped") }
        let bundle = try replacementBundle(vmID: vmID, instanceID: instanceID)

        let disks = BundleDisks(bundle: bundle, stateDirectory: stateDirectory)
        try disks.requireUsable(vmID: vmID)
        let externalFiles = disks.externalFiles

        // No signals. If cleanup fails, the confirmed bundle is still available for retry.
        let cleanup = try cleanupPurgedVM(vmID)
        for file in externalFiles { try FileManager.default.removeItem(at: file) }
        try FileManager.default.removeItem(at: bundle)
        stateLock.withLock {
            helpers.removeValue(forKey: vmID)
            helperProcesses.removeValue(forKey: vmID)
            expectedHelperStops.remove(vmID)
        }
        emit(type: "vm.purged", data: cleanup)
        return try RestHTTPResponse.jsonValue(200, .object([
            "apiVersion": .string("vzctl.dev/v1"), "command": .string("vm.delete-for-replacement"),
            "status": .string("ok"), "exit_code": .number(0),
            "vm": .object(["id": .string(vmID), "deleted": .bool(true)]),
            "identity": .object(["instance_id": .string(instanceID)]),
        ]))
    }
}
