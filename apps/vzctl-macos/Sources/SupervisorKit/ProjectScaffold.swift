import Darwin
import Foundation

public enum ProjectScaffold {
    public static func accepts(name: String) -> Bool {
        name != "default" && name.range(of: #"\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z"#, options: .regularExpression) != nil
    }

    /// The new directory is claimed before writing. If registration later fails,
    /// the complete project can be opened through the regular folder picker.
    public static func create(in parent: URL, name: String) throws -> URL {
        guard parent.isFileURL, !parent.path.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
        guard accepts(name: name) else {
            throw NativeMessage("Gültiger DNS-Name mit maximal 63 Zeichen erforderlich. „default“ ist reserviert.",
                                "Use a valid DNS name of at most 63 characters. “default” is reserved.")
        }
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        guard mkdir(folder.path, 0o755) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // Match the stack init defaults. Quote names that YAML could interpret as scalars.
        let yaml = """
        apiVersion: hypernetwork/v1
        kind: Environment
        metadata:
          name: "\(name)"
        spec:
          project: "\(name)"
          domain: "\(name).vz.test"
          dns:
            enabled: true
            hostResolver: true
            hostListen: "127.0.0.1:15353"
            forward: {enabled: true, upstream: system}
          images:
            ubuntu-base: {from: ubuntu-latest, role: base, tag: v1}
          networks:
            lan: {cidr: 10.80.0.0/24, mode: shared, dhcp: false, natEgress: true, backend: vmnet}
          routes: []
          policies: []
          vms: {}

        """
        do {
            try Data(yaml.utf8).write(to: folder.appendingPathComponent("hypernetwork.config.yaml"), options: .atomic)
        } catch {
            // rmdir only releases the newly claimed directory if it is still empty.
            _ = rmdir(folder.path)
            throw error
        }
        return folder
    }
}
