import Foundation
import SupervisorKit

/// One host folder bound into a guest, merged from the project declaration and
/// the mounts the VM reports at runtime.
struct MountBinding: Identifiable, Equatable {
    enum Status: Equatable {
        /// Reported by the VM (and declared, if the VM has a declaration).
        case active
        /// Declared, but the VM does not report it, e.g. before the next apply.
        case pending
        /// Reported by the VM, but missing from its declaration.
        case undeclared
    }

    let tag: String
    let hostPath: String?
    let target: String
    let readOnly: Bool
    let status: Status
    /// Tag to unmount with; nil when the app cannot remove this binding.
    let removableTag: String?
    var id: String { tag + "\u{0}" + target }

    /// Declared mounts first, in file order, then live mounts nobody declared.
    /// Without a declaration every live mount is active and removable.
    static func merge(declared: [DeclaredMount]?, volumes: [String: String], live: [VMMount]) -> [MountBinding] {
        guard let declared else {
            return live.map {
                MountBinding(tag: $0.name, hostPath: $0.source, target: $0.target, readOnly: $0.readOnly,
                             status: .active, removableTag: $0.name)
            }
        }
        var rest = live
        let wanted = declared.map { item in
            let index = rest.firstIndex { $0.name == item.source && $0.target == item.target }
            let match = index.map { rest.remove(at: $0) }
            return MountBinding(tag: item.source, hostPath: match?.source ?? volumes[item.source], target: item.target,
                                readOnly: match?.readOnly ?? item.readOnly, status: match == nil ? .pending : .active,
                                removableTag: item.source)
        }
        return wanted + rest.map {
            MountBinding(tag: $0.name, hostPath: $0.source, target: $0.target, readOnly: $0.readOnly,
                         status: .undeclared, removableTag: nil)
        }
    }

    /// Name of the project volume whose folder is `url`, if any.
    static func volume(for url: URL, in volumes: [String: String]) -> String? {
        let path = url.standardizedFileURL.path
        return volumes.keys.sorted().first { URL(fileURLWithPath: volumes[$0] ?? "").standardizedFileURL.path == path }
    }

    /// Host path without `..` segments and with `~` for the home folder.
    static func displayPath(_ path: String, home: String = NSHomeDirectory()) -> String {
        let clean = URL(fileURLWithPath: path).standardizedFileURL.path
        if clean == home { return "~" }
        return clean.hasPrefix(home + "/") ? "~" + clean.dropFirst(home.count) : clean
    }

    /// Mount point a new binding for `source` starts with in the editor.
    static func suggestedTarget(for source: String) -> String {
        let name = URL(fileURLWithPath: source).lastPathComponent
        return "/mnt/" + (name.isEmpty || name == "/" ? "data" : name)
    }
}
