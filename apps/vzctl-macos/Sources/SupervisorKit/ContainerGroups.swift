import Foundation

/// Containers that share an origin: the stack config, one Compose project,
/// manual runs, or unknown (a CLI without origin fields).
public struct ContainerGroup: Identifiable, Sendable {
    public enum Origin: Hashable, Sendable, Comparable {
        case stack, compose(String), manual, unknown
    }

    public let origin: Origin
    public let containers: [ProjectContainer]
    public var id: Origin { origin }
}

public extension ProjectContainer {
    var origin: ContainerGroup.Origin {
        switch source {
        case .stack: .stack
        case .compose: .compose(composeProject ?? "")
        case .manual: .manual
        case nil: .unknown
        }
    }
}

public extension ContainerResources {
    /// Stack containers first, then Compose projects by name, then the rest.
    /// Rows keep their order within a group.
    var groups: [ContainerGroup] {
        Dictionary(grouping: containers, by: \.origin)
            .sorted { $0.key < $1.key }
            .map { ContainerGroup(origin: $0.key, containers: $0.value) }
    }
}
