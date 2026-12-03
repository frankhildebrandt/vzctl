import CoreFoundation
import Foundation
import Observation
import SupervisorKit

public enum NativeTool: String, Sendable {
    case graph, terminal, topology
}

@MainActor @Observable
public final class NativeToolSession {
    public let tool: NativeTool
    public private(set) var topology: TopologyBridge?
    public let windowID: UUID
    public let scopeID: String
    public nonisolated let sessionID = UUID()
    public private(set) var ready = false
    public private(set) var closed = false
    public private(set) var connected = false
    public private(set) var exitStatus: Int32?
    public private(set) var error: NativeMessage?
    public private(set) var nodePosition: CGPoint?
    public private(set) var lastInput = ""
    public private(set) var columns: Int?
    public private(set) var rows: Int?

    @ObservationIgnored var language: NativeLanguage = .system
    @ObservationIgnored var theme: NativeTheme = .light
    @ObservationIgnored weak var host: NativeToolHost?
    @ObservationIgnored private var transport: TerminalTransport?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var recentInput: [UInt8] = []

    public init(tool: NativeTool, windowID: UUID, scopeID: String) {
        self.tool = tool
        self.windowID = windowID
        self.scopeID = scopeID
        nodePosition = tool == .graph ? CGPoint(x: 64, y: 64) : nil
        if scopeID.isEmpty || scopeID.utf8.count > 256 {
            error = NativeMessage("Der Werkzeugkontext ist ungültig.", "Invalid tool context.")
        }
    }

    public convenience init(terminal mode: TerminalMode, windowID: UUID, vmID: String) {
        self.init(tool: .terminal, windowID: windowID, scopeID: vmID)
        transport = TerminalTransport(mode: mode, vmID: vmID, state: TerminalTransport.stateDirectory())
    }

    private func startTerminal(_ transport: TerminalTransport, columns: Int, rows: Int) {
        started = true
        Task { [weak self] in
            do {
                let status = try await transport.run(columns: columns, rows: rows) {
                    self?.connected = true
                } output: { bytes in
                    guard let self, !self.closed, let host = self.host else { throw CancellationError() }
                    try await host.writeOutput(bytes)
                }
                guard let self, !self.closed else { return }
                self.exitStatus = status
                self.close()
            } catch {
                self?.fail((error as? NativeMessage) ?? NativeMessage(verbatim: error.localizedDescription))
            }
        }
    }

    public convenience init(project: SupervisorProject, windowID: UUID, client: SupervisorClient) {
        self.init(project: project, windowID: windowID, files: ProjectTopologyFiles(client: client, project: project))
    }

    public convenience init(project: SupervisorProject, windowID: UUID, files: any TopologyFiles) {
        self.init(tool: .topology, windowID: windowID, scopeID: project.id)
        topology = TopologyBridge(files: files)
    }

    public func checkTopologyChanges(_ answer: @escaping (Bool) -> Void) {
        guard ready, !closed, tool == .topology, let host else { answer(topology?.hasChanges == true); return }
        // Query at navigation time so a just-committed field or rule draft is included.
        host.send("topology.hasChanges", [:]) { value in answer(value as? Bool ?? true) }
    }

    public func fitTopology() {
        guard ready, !closed, tool == .topology else { return }
        host?.send("topology.fit", [:])
    }

    var contextFields: [String: Any] {
        ["v": 1, "tool": tool.rawValue, "windowID": windowID.uuidString,
         "scopeID": scopeID, "sessionID": sessionID.uuidString]
    }

    public func moveNode(to position: CGPoint) {
        guard ready, !closed, tool == .graph, Self.coordinate(position.x), Self.coordinate(position.y) else { return }
        host?.send("graph.position", ["nodeID": "fixture-vm", "x": position.x, "y": position.y])
    }

    public func sendOutput(_ bytes: [UInt8]) {
        guard ready, !closed, tool == .terminal, !bytes.isEmpty, bytes.count <= 4096 else { return }
        host?.send("terminal.output", ["bytes": bytes.map(Int.init)])
    }

    public func resizeTerminal(columns: Int, rows: Int) {
        guard ready, !closed, tool == .terminal, (1...1000).contains(columns), (1...500).contains(rows) else { return }
        host?.send("terminal.size", ["cols": columns, "rows": rows])
    }

    public func close() {
        guard !closed else { return }
        topology?.close()
        closed = true
        connected = false
        transport?.close()
        host?.closePage(notifyTerminal: tool == .terminal && ready)
        ready = false
    }

    func fail(_ message: NativeMessage) {
        guard !closed else { return }
        error = message
        close()
    }

    private static func coordinate(_ value: Double) -> Bool { value.isFinite && abs(value) <= 10_000 }

    // WKScriptMessage bridges both JS booleans and numbers into NSNumber.
    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }

    static func integer(_ value: Any?, in range: ClosedRange<Int>) -> Int? {
        guard let number = number(value), let result = Int(exactly: number), range.contains(result) else { return nil }
        return result
    }

    @discardableResult
    func receive(_ value: Any) -> Bool {
        guard !closed, error == nil, let fields = value as? [String: Any], fields.count == 7,
              Self.integer(fields["v"], in: 1...1) == 1, fields["tool"] as? String == tool.rawValue,
              fields["windowID"] as? String == windowID.uuidString, fields["scopeID"] as? String == scopeID,
              fields["sessionID"] as? String == sessionID.uuidString, let type = fields["type"] as? String,
              let payload = fields["payload"] as? [String: Any] else { return false }
        if type == "ready" {
            guard !ready, payload.isEmpty else { return false }
            ready = true
            host?.send("ui.locale", ["locale": language("deDE", "enUS")])
            host?.send("ui.theme", ["theme": theme.rawValue])
            if let nodePosition { moveNode(to: nodePosition) }
            return true
        }
        guard ready else { return false }
        if let topology { return topology.receive(type, payload, in: self) }
        switch (tool, type) {
        case (.graph, "graph.move"):
            guard payload.count == 3, payload["nodeID"] as? String == "fixture-vm",
                  let x = Self.number(payload["x"]), let y = Self.number(payload["y"]),
                  Self.coordinate(x), Self.coordinate(y) else { return false }
            nodePosition = CGPoint(x: x, y: y)
        case (.terminal, "terminal.input"):
            guard payload.count == 1, let values = payload["bytes"] as? [Any],
                  !values.isEmpty, values.count <= 4096 else { return false }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(values.count)
            for value in values {
                guard let byte = Self.integer(value, in: 0...255) else { return false }
                bytes.append(UInt8(byte))
            }
            if let transport {
                do { try transport.write(Data(bytes)) } catch { fail((error as? NativeMessage) ?? NativeMessage(verbatim: error.localizedDescription)) }
                return true
            }
            // Only the standalone test terminal echoes and displays local input.
            recentInput.append(contentsOf: bytes)
            if recentInput.count > 4096 { recentInput.removeFirst(recentInput.count - 4096) }
            lastInput = String(decoding: recentInput, as: UTF8.self)
            sendOutput(bytes)
        case (.terminal, "terminal.resize"):
            guard payload.count == 2, let columns = Self.integer(payload["cols"], in: 1...1000),
                  let rows = Self.integer(payload["rows"], in: 1...500) else { return false }
            self.columns = columns
            self.rows = rows
            if let transport {
                if started { transport.resize(columns: columns, rows: rows) }
                else { startTerminal(transport, columns: columns, rows: rows) }
            }
        case (.terminal, "terminal.close"):
            guard payload.isEmpty else { return false }
            close()
        default: return false
        }
        return true
    }
}
