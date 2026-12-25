import Foundation
import VzDaemonKit

/// Disk images of a VM bundle that live on an external volume: `*.raw` links
/// through `volumes/<uuid>` of the state directory (`docs/specs/storage-v1.md`).
struct BundleDisks {
    let bundle: URL
    let stateDirectory: URL

    private var volumes: String { stateDirectory.appendingPathComponent("volumes").path + "/" }

    /// Where the links point, connected or not. Links the user made are not ours.
    var externalFiles: [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: bundle.path)) ?? []
        return names.filter { $0.hasSuffix(".raw") }
            .compactMap { Self.target(of: bundle.appendingPathComponent($0).path) }
            .filter { $0.hasPrefix(volumes) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Fails with the volume's name while a disk of the VM is out of reach.
    func requireConnected(vmID: String) throws {
        guard let missing = externalFiles.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) else { return }
        throw RestRouteError(409, .failedPrecondition,
                             "volume \"\(volumeName(of: missing))\" is not connected; connect it to use \(vmID)")
    }

    /// `volumes/<uuid>` points at `/Volumes/<name>/vzctl/<uuid>`.
    private func volumeName(of file: URL) -> String {
        let uuid = String(file.path.dropFirst(volumes.count).prefix { $0 != "/" })
        guard let home = Self.target(of: volumes + uuid) else { return uuid }
        return URL(fileURLWithPath: home).deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
    }

    private static func target(of link: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: link)
    }
}
