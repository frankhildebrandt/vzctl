import CoreFoundation
import Foundation
import Observation
import SupervisorKit

@MainActor @Observable
public final class TopologyBridge {
    public private(set) var saving = false
    private let files: any TopologyFiles
    private var source: String?
    private var layout: String?
    @ObservationIgnored private var request: Task<Void, Never>?

    init(files: any TopologyFiles) { self.files = files }

    func close() { request?.cancel() }

    func receive(_ type: String, _ payload: [String: Any], in session: NativeToolSession) -> Bool {
        if type == "topology.saving" {
            guard payload.count == 1, let flag = payload["value"] as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
            saving = flag.boolValue
            return true
        }
        guard request == nil, let id = NativeToolSession.integer(payload["id"], in: 1...Int(Int32.max)) else {
            return false
        }
        let operation: Operation
        switch type {
        case "topology.load" where payload.count == 1: operation = .load
        case "topology.validate" where source != nil && payload.count == 1: operation = .validate
        case "topology.writeConfig", "topology.writeDiagram":
            guard source != nil, payload.count == 2, let text = payload["text"] as? String else { return false }
            guard text.utf8.count <= 8 * 1024 * 1024 else {
                session.host?.send("topology.reply", ["id": id, "error": session.language("Die Datei überschreitet das REST-Limit von 8 MiB.", "The file exceeds the 8 MiB REST limit.")])
                return true
            }
            operation = .write(type == "topology.writeConfig" ? .config : .diagram, text)
        default: return false
        }
        request = Task { [weak session] in
            var reply: [String: Any] = ["id": id]
            do {
                switch operation {
                case .load:
                    source = nil
                    let yaml = try await files.config()
                    do { layout = try await files.diagram() }
                    catch {
                        throw NativeMessage(".vzctl/diagram.json konnte nicht geladen werden.",
                                            "Could not load .vzctl/diagram.json.").appending(NativeMessage(error))
                    }
                    source = yaml
                    reply["yaml"] = yaml
                    reply["layout"] = layout as Any? ?? NSNull()
                case let .write(file, text):
                    try await write(file, text)
                case .validate:
                    reply["valid"] = try await files.validate()
                }
            } catch {
                reply["error"] = NativeMessage(error).text(session?.language ?? .system)
            }
            request = nil
            guard !Task.isCancelled, let session, !session.closed else { return }
            session.host?.send("topology.reply", reply)
        }
        return true
    }

    // Detect changes made by another editor between load and save. An identical
    // file also acknowledges a previous PUT whose response was interrupted.
    private func write(_ file: ProjectTopologyFiles.File, _ text: String) async throws {
        let current = try await (file == .config ? files.config() : files.diagram())
        if current != text {
            guard current == (file == .config ? source : layout) else {
                throw NativeMessage("Die Datei wurde außerhalb dieses Fensters geändert. Bitte öffne die Topologie erneut.",
                                    "The file changed outside this window. Reopen the topology.")
            }
            try await files.write(file, text: text)
        }
        if file == .config { source = text } else { layout = text }
    }

    private enum Operation { case load, validate, write(ProjectTopologyFiles.File, String) }
}
