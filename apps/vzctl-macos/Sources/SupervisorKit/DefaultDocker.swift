import Foundation

/// Identity of the host-global default Docker VM `default/docker`; matches
/// `crates/vzctl/src/docker/default_vm.rs`. Stacks cannot use its project.
public enum DefaultDocker {
    public static let project = "default"
    public static let vm = "docker"
}
