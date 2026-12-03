import AppKit
import Observation
import SupervisorKit

/// One helper connection together with its screen. The session owns the native
/// view, so output, scrollback and selection survive tab, page and VM changes.
@MainActor @Observable
public final class TerminalSession {
    public let windowID: UUID
    public let scopeID: String
    public nonisolated let sessionID = UUID()
    public private(set) var closed = false
    public private(set) var connected = false
    public private(set) var exitStatus: Int32?
    public private(set) var error: NativeMessage?
    public private(set) var columns: Int?
    public private(set) var rows: Int?

    @ObservationIgnored private let transport: TerminalTransport
    @ObservationIgnored private var started = false
    /// A detach prefix (Ctrl-P) held back until the next input decides about it.
    @ObservationIgnored private(set) var heldPrefix: [UInt8]?
    @ObservationIgnored private var holdsNextInput = false
    @ObservationIgnored private(set) lazy var surface = TerminalSurface(session: self)
    @ObservationIgnored var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    public convenience init(terminal mode: TerminalMode, windowID: UUID, vmID: String) {
        self.init(windowID: windowID, transport: TerminalTransport(mode: mode, vmID: vmID,
                                                                   state: TerminalTransport.stateDirectory()))
    }

    init(windowID: UUID, transport: TerminalTransport) {
        self.windowID = windowID
        self.transport = transport
        scopeID = transport.vmID
        if scopeID.isEmpty || scopeID.utf8.count > 256 {
            error = NativeMessage("Der Werkzeugkontext ist ungültig.", "Invalid tool context.")
            closed = true
        }
    }

    isolated deinit { transport.close() }

    public func close() {
        guard !closed else { return }
        closed = true
        connected = false
        heldPrefix = nil
        transport.close()
    }

    private func fail(_ failure: any Error) {
        guard !closed else { return }
        error = (failure as? NativeMessage) ?? NativeMessage(verbatim: failure.localizedDescription)
        close()
    }

    // MARK: Size

    /// The first real size opens the connection.
    func resize(columns: Int, rows: Int) {
        guard !closed, (2...1000).contains(columns), (1...500).contains(rows),
              self.columns != columns || self.rows != rows else { return }
        self.columns = columns
        self.rows = rows
        if started { transport.resize(columns: columns, rows: rows) } else { start(columns: columns, rows: rows) }
    }

    private func start(columns: Int, rows: Int) {
        started = true
        Task { [weak self, transport] in
            do {
                let status = try await transport.run(columns: columns, rows: rows) {
                    self?.connected = true
                } output: { bytes in
                    // Parsing finishes before the next bounded chunk is read.
                    guard let self, !self.closed else { throw CancellationError() }
                    self.surface.receive(bytes)
                    await Task.yield()
                }
                guard let self, !self.closed else { return }
                self.exitStatus = status
                self.close()
            } catch {
                self?.fail(error)
            }
        }
    }

    // MARK: Input

    /// Runs `body` and holds back whatever the terminal encodes for Ctrl-P.
    func holdPrefix(_ body: () -> Void) {
        guard !closed else { return }
        holdsNextInput = true
        body()
        holdsNextInput = false
    }

    /// Ctrl-Q after a held Ctrl-P. Returns false if the key belongs to the guest.
    func detachAfterPrefix() -> Bool {
        guard !closed, heldPrefix != nil else { return false }
        close()
        return true
    }

    func input(_ bytes: ArraySlice<UInt8>, keyRelease: Bool = false) {
        guard !closed, !bytes.isEmpty else { return }
        if keyRelease, heldPrefix != nil {
            heldPrefix?.append(contentsOf: bytes)
            return
        }
        var output: [UInt8] = []
        if holdsNextInput {
            output = heldPrefix ?? []
            heldPrefix = Array(bytes)
            transmit(output)
            return
        }
        for byte in bytes {
            if let prefix = heldPrefix {
                heldPrefix = nil
                if byte == 0x11 {
                    transmit(output)
                    close()
                    return
                }
                output += prefix
            }
            if byte == 0x10 { heldPrefix = [byte] } else { output.append(byte) }
        }
        transmit(output)
    }

    /// Also carries terminal replies, which never take part in the detach sequence.
    func transmit(_ bytes: [UInt8]) {
        do {
            for offset in stride(from: 0, to: bytes.count, by: 4096) where !closed {
                try transport.write(Data(bytes[offset..<min(offset + 4096, bytes.count)]))
            }
        } catch { fail(error) }
    }

    // MARK: Links

    /// Guest output is untrusted: only plain web addresses may leave the terminal.
    nonisolated static func webURL(_ link: String) -> URL? {
        let allowed = link.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .surrogate, .unassigned: false
            default: true
            }
        }
        guard allowed, let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host()?.isEmpty == false else { return nil }
        return url
    }

    func openLink(_ link: String) {
        if let url = Self.webURL(link) { openURL(url) }
    }
}
