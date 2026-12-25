import Foundation
import Observation

public struct ImageInventory: Decodable, Sendable {
    public struct CatalogEntry: Decodable, Sendable {
        public let alias: String
        public let aliases: [String]?
        public let distribution: String
        public let release: String
    }

    public struct Tag: Decodable, Identifiable, Sendable {
        public let tag: String
        public let baked: Bool
        public let sealed: Bool
        public let path: String?
        public let agent_version: String?
        public var id: String { tag }
    }

    public struct Local: Decodable, Identifiable, Sendable {
        public let alias: String
        public let canonical_alias: String?
        public let aliases: [String]?
        public let distribution: String?
        public let release: String?
        public let architecture: String?
        public let path: String?
        public let tags: [Tag]?
        public let baked: Bool?
        public let sealed: Bool?
        public var id: String { alias }
    }

    public struct Summary: Decodable, Sendable {
        public let images_dir: String?
        public let host_agent_version: String?
    }

    public let images: [Local]
    public let catalog: [CatalogEntry]
    public let summary: Summary?

    public var aliases: [String] {
        var names = Set(catalog.flatMap { [$0.alias] + ($0.aliases ?? []) })
        for image in images {
            names.insert(image.alias)
            names.formUnion(image.aliases ?? [])
            if let canonical = image.canonical_alias { names.insert(canonical) }
        }
        return names.filter { !$0.isEmpty }.sorted()
    }

    public func local(_ alias: String) -> Local? {
        images.first { $0.alias == alias } ??
            images.first { $0.canonical_alias == alias || $0.aliases?.contains(alias) == true }
    }
}

public enum ImageAction: String, Sendable, CaseIterable {
    case pull, bake, seal, rebake
    public var title: String { rawValue.capitalized }
}

public struct ImageOperation: Identifiable, Sendable {
    public let id = UUID()
    public let action: ImageAction
    public let alias: String
    public let tag: String?
    public let replacesTag: Bool

    public var target: String { tag.map { alias + "@" + $0 } ?? alias }
}

public enum ImageRunState: Sendable {
    case submitting, queued, running, succeeded, failed, unavailable

    public func label(_ l: NativeLanguage) -> String {
        switch self {
        case .submitting: l("Wird eingereicht", "Submitting")
        case .queued: l("Wartet", "Queued")
        case .running: l("Läuft", "Running")
        case .succeeded: l("Erfolgreich", "Succeeded")
        case .failed: l("Fehlgeschlagen", "Failed")
        case .unavailable: l("Status unbekannt", "Status unknown")
        }
    }

    var pending: Bool { self == .submitting || self == .queued || self == .running }
}

@MainActor @Observable
public final class ImageResourceModel {
    public private(set) var inventory: ImageInventory?
    public private(set) var loading = false
    public private(set) var inventoryError: NativeMessage?
    public private(set) var operation: ImageOperation?
    public private(set) var jobID: String?
    public private(set) var runState: ImageRunState?
    public private(set) var jobMessage: NativeMessage?
    public private(set) var log: [String] = []
    public private(set) var logMayHaveGap = false
    public var busy: Bool { runState?.pending == true }

    private let client: SupervisorClient
    private let pollInterval: Duration
    @ObservationIgnored private var previousLog: [String] = []
    @ObservationIgnored private var inventoryGeneration = 0

    public convenience init(client: SupervisorClient) {
        self.init(client: client, pollInterval: .milliseconds(500))
    }

    init(client: SupervisorClient, pollInterval: Duration) {
        self.client = client
        self.pollInterval = pollInterval
    }

    /// `quietly` keeps the page usable while it only looks for changes by others.
    public func reload(quietly: Bool = false) async {
        inventoryGeneration += 1
        let generation = inventoryGeneration
        loading = !quietly || inventory == nil
        defer { if generation == inventoryGeneration { loading = false } }
        do {
            let latest = try await client.get("/v1/images", as: ImageInventory.self)
            if generation == inventoryGeneration {
                inventory = latest
                inventoryError = nil
            }
        } catch {
            if !Task.isCancelled && generation == inventoryGeneration {
                inventoryError = NativeMessage(error)
            }
        }
    }

    public static func validTag(_ tag: String) -> Bool {
        let bytes = tag.utf8
        func alphanumeric(_ value: UInt8) -> Bool {
            (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
        }
        guard (1...64).contains(bytes.count), let first = bytes.first, alphanumeric(first) else { return false }
        return bytes.dropFirst().allSatisfy { alphanumeric($0) || $0 == 46 || $0 == 95 || $0 == 45 }
    }

    public func proposal(_ action: ImageAction, alias: String, tag: String) -> ImageOperation? {
        guard !busy, !loading, let inventory, inventoryError == nil, inventory.aliases.contains(alias) else { return nil }
        if action == .pull { return ImageOperation(action: action, alias: alias, tag: nil, replacesTag: false) }
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validTag(tag), let image = inventory.local(alias) else { return nil }
        let pin = image.tags?.first { $0.tag == tag }
        // Seal of a baked-only pin is the regular next step. Rebake replaces the
        // tag's artifacts in one backend job; its force behavior is server-owned.
        let legacy = image.tags == nil
        let replace = action == .rebake
            || (action == .bake && (pin != nil || (legacy && (image.baked == true || image.sealed == true))))
            || (action == .seal && (pin?.sealed == true || (legacy && image.sealed == true)))
        return ImageOperation(action: action, alias: alias, tag: tag, replacesTag: replace)
    }

    @discardableResult
    public func start(_ request: ImageOperation, confirmed: Bool = false) -> Bool {
        guard let current = proposal(request.action, alias: request.alias, tag: request.tag ?? ""),
              !current.replacesTag || confirmed, !request.replacesTag || confirmed,
              request.id != operation?.id else { return false }
        operation = request
        jobID = nil
        jobMessage = nil
        runState = .submitting
        log = []
        previousLog = []
        logMayHaveGap = false
        // This is a host job. The app owns the model; a view disappearing must not
        // cancel the submission, restart the command or detach its log observer.
        Task { await run(request, replacing: current.replacesTag && confirmed) }
        return true
    }

    private func run(_ request: ImageOperation, replacing: Bool) async {
        struct Parameters: Encodable { let tag: String; let force: Bool? }
        let accepted: String
        do {
            let body = try request.tag.map { tag in
                try JSONEncoder().encode(Parameters(tag: tag, force: replacing && request.action != .rebake ? true : nil))
            }
            let path = "/v1/images/\(SupervisorClient.segment(request.alias))/\(request.action.rawValue)"
            guard case let .accepted(id) = try await client.request(.post, path: path, body: body) else {
                throw SupervisorProtocolError.unexpectedResponse
            }
            accepted = id
            jobID = id
            runState = .queued
        } catch {
            let uncertain = error as? SupervisorAPIError == nil
            runState = uncertain ? .unavailable : .failed
            let detail = NativeMessage(error)
            jobMessage = uncertain ? NativeMessage("Keine Job-ID empfangen. Annahme durch den Supervisor unklar.",
                                                    "No job ID received. The supervisor may have accepted the job.").appending(detail) : detail
            return
        }

        while true {
            do {
                let job = try await client.job(accepted)
                updateLog(job.log)
                jobMessage = job.error.map(NativeMessage.init(verbatim:))
                switch job.status {
                case .queued: runState = .queued
                case .running: runState = .running
                case .succeeded, .failed:
                    runState = job.status == .succeeded ? .succeeded : .failed
                    if jobMessage == nil, let result = job.result {
                        struct ResultBody: Decodable {
                            struct Summary: Decodable { let message: String? }
                            let summary: Summary?
                        }
                        jobMessage = (try? JSONDecoder().decode(ResultBody.self, from: result))?.summary?.message.map(NativeMessage.init(verbatim:))
                    }
                    await reload()
                    return
                }
            } catch {
                jobMessage = NativeMessage(error)
                guard SupervisorClient.isTransient(error) else { runState = .unavailable; return }
            }
            do { try await Task.sleep(for: pollInterval) } catch { return }
        }
    }

    private func updateLog(_ window: [String]) {
        guard window != previousLog else { return }
        defer { previousLog = window }
        // The supervisor retains the last 500 lines and may update the last progress
        // line in place. Keep every observed line across rolling snapshots.
        if previousLog.isEmpty {
            log.append(contentsOf: window)
            if window.count >= 500 { logMayHaveGap = true }
            return
        }
        guard !window.isEmpty else { return }
        for start in previousLog.indices {
            let overlap = previousLog.count - start
            guard overlap <= window.count,
                  previousLog[start...].dropLast().elementsEqual(window.prefix(overlap - 1)) else { continue }
            let old = previousLog[previousLog.count - 1], new = window[overlap - 1]
            if old != new {
                guard Self.progressLine(old), Self.progressLine(new) else { continue }
                log[log.count - 1] = new
            }
            log.append(contentsOf: window.dropFirst(overlap))
            return
        }
        // No cursor or sequence number is exposed in v1. A full window with no
        // overlap can represent more output than the supervisor still retains.
        if window.count >= 500 { logMayHaveGap = true }
        log.append(contentsOf: window)
    }

    private static func progressLine(_ line: String) -> Bool {
        guard let range = line.range(of: #"[0-9]{1,3}%\s*$"#, options: .regularExpression),
              let value = Int(line[range].prefix(while: { $0.isNumber })) else { return false }
        return value <= 100
    }
}
