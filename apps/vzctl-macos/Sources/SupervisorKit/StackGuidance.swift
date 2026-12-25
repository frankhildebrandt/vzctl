import Foundation

/// What a project looks like from a distance: one dot in the sidebar, the
/// menu bar and the quick-open list. A stopped project is a normal state.
public enum ProjectTone: Sendable {
    case running, partial, stopped, working, attention, unknown
}

/// The single most useful thing to do next on a project's operations page.
public enum StackNextStep: Equatable, Sendable {
    case loading
    case unavailable
    case working
    /// Another client works on the stack; `step` is where its journal stands.
    case locked(step: String?)
    case recover(resumable: Bool)
    case declare
    case start
    case connect(StoragePlace)
    case startMissing(running: Int, total: Int)
    case inspect
    case apply(changes: Int, breaking: Bool)
    case upToDate
    case review

    public static func next(status: StackStatus?, current: Bool, busy: Bool, plan: StackPlan?,
                            resumable: Bool = true, now: Date = Date()) -> Self {
        if busy { return .working }
        guard let status else { return .loading }
        guard current else { return .unavailable }
        if let recovery = status.recovery, recovery.isActive(at: now) { return .locked(step: recovery.journal?.step) }
        if status.recovery?.journal != nil { return .recover(resumable: resumable) }
        if let place = status.unreachableStorage { return .connect(place) }
        if let plan {
            return plan.actions.isEmpty ? .upToDate
                : .apply(changes: plan.actions.count, breaking: plan.actions.contains(where: \.breaking))
        }
        let vms = status.inventory?.items ?? []
        switch status.inventory?.phase {
        case "down": return vms.isEmpty ? .declare : .start
        case "partial":
            return .startMissing(running: vms.count { $0.present && $0.state == "running" }, total: vms.count)
        case "failed": return .inspect
        case "running": return status.health?.summary.health == "critical" ? .inspect : .review
        case "starting", "stopping", "reconciling": return .working
        default: return vms.isEmpty && status.inventory != nil ? .declare : .review
        }
    }
}

extension StackStatus {
    /// Runtime IDs always carry the project namespace, declarations may not.
    public var runtimeVMs: [ProjectVM] {
        (inventory?.items ?? []).map { vm in
            guard !vm.id.contains("/"), let namespace = inventory?.project, !namespace.isEmpty else { return vm }
            return ProjectVM(id: namespace + "/" + vm.id, state: vm.state, name: vm.name,
                             present: vm.present, graphics: vm.graphics, storage: vm.storage)
        }
    }

    /// The first place out of reach that a VM of the stack needs.
    public var unreachableStorage: StoragePlace? {
        (inventory?.items ?? []).compactMap(\.storage).first { $0.problem != nil }
    }

    public var runningVMCount: Int { (inventory?.items ?? []).count { $0.present && $0.state == "running" } }
}

extension ProjectOperations {
    public var tone: ProjectTone {
        if busy { return .working }
        guard let status, statusIsCurrent else { return .unknown }
        if status.recovery?.isActive(at: Date()) == true { return .working }
        if status.recovery?.journal != nil || status.unreachableStorage != nil { return .attention }
        let degraded = ["critical", "degraded"].contains(status.health?.summary.health)
        switch status.inventory?.phase {
        case "running": return degraded ? .attention : .running
        case "partial": return degraded ? .attention : .partial
        case "failed": return .attention
        case "starting", "stopping", "reconciling": return .working
        case "down": return .stopped
        default: return .unknown
        }
    }
}
