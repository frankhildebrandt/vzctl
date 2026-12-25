import Foundation
import VzDaemonKit

/// Coalesces card/detail polling without hiding changes to the stack YAML.
/// Failed collections are never cached. Mutations invalidate existing entries.
final class RestStatusCache: @unchecked Sendable {
    private struct Entry {
        var config: Data?
        var value: JSONValue
        var expires: Date
    }

    private let condition = NSCondition()
    private var entries: [String: Entry] = [:]
    private var collecting = Set<String>()
    private var generation = 0
    private let lifetime: TimeInterval
    private let now: () -> Date

    init(lifetime: TimeInterval = 15, now: @escaping () -> Date = Date.init) {
        self.lifetime = lifetime
        self.now = now
    }

    func invalidate() {
        condition.lock()
        generation += 1
        entries.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    /// Drops the snapshots an event made obsolete: those of its project, or all
    /// of them when the event concerns the host.
    func invalidate(after event: String, data: [String: JSONValue]) {
        switch event {
        case "vm.state": invalidate(project: Self.project(of: data["vm_id"], separator: "/"))
        case "apply.started", "apply.finished": invalidate(project: Self.project(of: data["stack_id"], separator: ":"))
        case "apply.failed", "storage.status.changed": invalidate()
        default: break
        }
    }

    private static func project(of id: JSONValue?, separator: Character) -> String? {
        guard case let .string(id)? = id, let end = id.firstIndex(of: separator) else { return nil }
        return String(id[..<end])
    }

    private func invalidate(project: String?) {
        guard let project else { return invalidate() }
        condition.withLock {
            generation += 1
            entries = entries.filter { Self.project(ofBundle: $0.value.value) != project }
        }
    }

    private static func project(ofBundle bundle: JSONValue) -> String? {
        guard case let .object(root) = bundle, case let .object(sections)? = root["sections"],
              case let .object(stack)? = sections["stack"], case let .object(data)? = stack["data"],
              case let .string(project)? = data["project"] else { return nil }
        return project
    }

    func get(path: String, config: Data?, build: () throws -> JSONValue) throws -> JSONValue {
        condition.lock()
        while collecting.contains(path) { condition.wait() }
        if let entry = entries[path], entry.config == config, entry.expires > now() {
            condition.unlock()
            return entry.value
        }
        let startedGeneration = generation
        collecting.insert(path)
        condition.unlock()
        do {
            let value = try build()
            condition.lock()
            if generation == startedGeneration {
                // Polling arbitrary historical paths must not grow memory forever.
                entries = entries.filter { $0.value.expires > now() }
                if entries.count >= 128 { entries.removeAll() }
                entries[path] = Entry(config: config, value: value, expires: now().addingTimeInterval(lifetime))
            }
            collecting.remove(path)
            condition.broadcast()
            condition.unlock()
            return value
        } catch {
            condition.lock()
            collecting.remove(path)
            condition.broadcast()
            condition.unlock()
            throw error
        }
    }
}
