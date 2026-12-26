import Foundation
import Yams

public enum UplinkProvider: String, Codable, CaseIterable, Sendable {
    case oidc, github, discord, microsoft
    public var defaultScopes: [String] {
        switch self {
        case .github: ["read:user", "user:email"]
        case .discord: ["identify", "email"]
        default: ["openid", "profile", "email"]
        }
    }
}

public struct Uplink: Codable, Equatable, Sendable {
    public var type: UplinkProvider?
    public var issuer, tenant, clientID, clientSecretFile: String?
    public var scopes: [String]?
    public var getUserInfo: Bool?
    public init() {}
}

public enum UplinkScope: Hashable, Sendable {
    case host, stack(URL)
}

public struct UplinkSnapshot: Equatable, Sendable {
    public let uplink: Uplink?
    public let secretPresent: Bool
    fileprivate let source: String
    fileprivate let scope: UplinkScope
}

public struct UplinkSettings: Sendable {
    let state: URL
    public init(state: URL) { self.state = state }

    public static var current: Self {
        get throws {
            let path = ProcessInfo.processInfo.environment["VZCTL_STATE_DIR"]
                ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/vzctl").path
            guard path.hasPrefix("/"), !path.utf8.contains(0),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw SettingsError.invalidPath
            }
            return Self(state: URL(fileURLWithPath: path))
        }
    }

    private func config(_ scope: UplinkScope, create: Bool) throws -> (ScopedDirectory, String) {
        switch scope {
        case .host:
            return try (ScopedDirectory(root: state, create: create).directory("config", create: create), "oidc-uplink.yaml")
        case .stack(let folder):
            return try (ScopedDirectory(root: folder), "hypernetwork.config.yaml")
        }
    }

    private func secretDirectory(_ project: String?, create: Bool) throws -> ScopedDirectory {
        if let project { return try .projectSecrets(state: state, project: project, create: create) }
        return try ScopedDirectory(root: state, create: create).directory("config", create: create)
            .directory("oidc", create: create)
    }

    private func source(_ scope: UplinkScope) throws -> String {
        do {
            let (dir, name) = try config(scope, create: false)
            return try dir.read(name)
        } catch let error as POSIXError where scope == .host && error.code == .ENOENT { return "" }
    }

    private func document(_ yaml: String, scope: UplinkScope) throws -> (Node, String?) {
        guard let root = try? Yams.compose(yaml: yaml.isEmpty && scope == .host ? "{}" : yaml),
              root.mapping != nil else { throw SettingsError.invalidDocument }
        if scope == .host { return (root, nil) }
        guard let project = root["spec"]?["project"]?.string, !project.isEmpty else { throw SettingsError.invalidDocument }
        guard project.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$"#, options: .regularExpression) != nil,
              !project.contains(".."), !project.contains(where: { $0.isNewline }) else { throw SettingsError.invalidPath }
        guard root["spec"]?["oidc"]?.mapping != nil else { throw SettingsError.noOIDC }
        return (root, project)
    }

    public func load(_ scope: UplinkScope) throws -> UplinkSnapshot {
        let yaml = try source(scope)
        let (root, project) = try document(yaml, scope: scope)
        let node = scope == .host ? root["uplink"] : root["spec"]?["oidc"]?["uplink"]
        let uplink: Uplink?
        do { uplink = try node.map { try YAMLDecoder().decode(Uplink.self, from: $0) } }
        catch { throw SettingsError.invalidDocument }
        let present: Bool
        do {
            present = try secretDirectory(project, create: false).exists(project == nil ? "client-secret" : "uplink-secret")
        } catch let error as POSIXError where error.code == .ENOENT { present = false }
        return UplinkSnapshot(uplink: uplink, secretPresent: present, source: yaml, scope: scope)
    }

    public func save(_ value: Uplink?, secret: String, replacing original: UplinkSnapshot,
                     client: SupervisorClient? = nil) async throws -> UplinkSnapshot {
        let scope = original.scope
        var uplink = value
        if let issuer = uplink?.issuer {
            guard try HostLinks.webURL(issuer).scheme == "https" else { throw SettingsError.invalidURL }
        }
        if scope == .host {
            guard let value, value.clientID?.isEmpty == false else { throw SettingsError.invalidClient }
            let provider = value.type ?? .oidc
            uplink?.type = provider
            if provider == .microsoft, value.tenant?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { throw SettingsError.invalidTenant }
            if provider == .oidc, value.issuer?.isEmpty != false { throw SettingsError.invalidURL }
            uplink?.clientSecretFile = "client-secret"
        } else if let reference = uplink?.clientSecretFile, reference != "host", reference != "uplink-secret" {
            // Existing custom references may be preserved. The editor can only
            // create references to the two canonical secret locations.
            guard reference == original.uplink?.clientSecretFile, secret.isEmpty else { throw SettingsError.invalidPath }
        }

        let normalized = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let upload: ProjectSecretEndpoint?
        if scope != .host, uplink?.clientSecretFile == "uplink-secret", !normalized.isEmpty {
            guard let client, let project = try document(original.source, scope: scope).1 else {
                throw SettingsError.secretStagingUnsupported
            }
            upload = ProjectSecretEndpoint(client: client, project: project)
            try await upload?.checkSupport()
        } else {
            upload = nil
        }

        let (dir, name) = try config(scope, create: true)
        let lock = try dir.lock("." + name + ".lock")
        defer { ScopedDirectory.unlock(lock) }
        let latest = try dir.exists(name) ? dir.read(name) : ""
        guard latest.utf8.elementsEqual(original.source.utf8) else { throw SettingsError.changed }
        var (root, project) = try document(latest, scope: scope)
        let previous = scope == .host ? root["uplink"] : root["spec"]?["oidc"]?["uplink"]
        var update = try uplink.map { try YAMLEncoder().encode($0) }.flatMap { try Yams.compose(yaml: $0) }
        // Keep fields introduced by a newer writer when editing existing settings.
        if let previous = previous?.mapping, update != nil {
            let known = ["type", "issuer", "tenant", "clientID", "clientSecretFile", "scopes", "getUserInfo"]
            for (key, node) in previous where !known.contains(key.string ?? "") { update?[key] = node }
        }
        if scope == .host { root.mapping?["uplink"] = update }
        else { root["spec"]?["oidc"]?.mapping?["uplink"] = update }

        // A secret-only rotation keeps even comments and spelling inside the override.
        let serialized = scope != .host && uplink == original.uplink ? latest
            : try render(root, original: latest, scope: scope, update: update)
        let yaml = scope == .host || serialized == latest ? serialized : try YAMLComments.retainingComments(from: latest, in: serialized)
        let stagedConfig = try dir.stage(yaml, as: name, preserveMode: true)
        let secretFile = project == nil ? "client-secret" : "uplink-secret"
        var pendingSecret: ScopedDirectory.PendingFile?
        if uplink?.clientSecretFile == secretFile {
            let secrets = try secretDirectory(project, create: true)
            if let upload {
                pendingSecret = try await upload.stage(normalized + "\n", in: secrets)
                // A text editor may have ignored flock while the REST request was in flight.
                guard try dir.read(name).utf8.elementsEqual(original.source.utf8) else { throw SettingsError.changed }
            } else if scope == .host && !normalized.isEmpty {
                pendingSecret = try secrets.stage(normalized + "\n", as: secretFile)
            } else if try !secrets.exists(secretFile) { throw SettingsError.missingSecret }
        }
        if let pendingSecret { try pendingSecret.publishSecret(with: stagedConfig) }
        else { try stagedConfig.commit() }
        return try load(scope)
    }

    /// Splice the changed field in block-style project YAML to preserve adjacent
    /// comments, aliases and quoting. Check equivalence before using the splice.
    private func render(_ root: Node, original: String, scope: UplinkScope, update: Node?) throws -> String {
        guard scope != .host, let previous = try Yams.compose(yaml: original)?["spec"]?["oidc"],
              let oidc = previous.mapping else { return try Yams.serialize(node: root) }
        var lines = original.components(separatedBy: "\n")
        // Inline maps (including oidc: {}) can share a line with other fields and comments.
        if let mark = previous.mark, var replacement = root["spec"]?["oidc"]?.mapping {
            let line = lines[mark.line - 1]
            let suffix = line.unicodeScalars.dropFirst(mark.column - 1)
            if suffix.first == "{" {
                replacement.style = .flow
                let flow = try Yams.serialize(node: .mapping(replacement)).trimmingCharacters(in: .newlines)
                for close in suffix.indices where suffix[close] == "}" {
                    let end = suffix.index(after: close)
                    let before = String(suffix[..<end])
                    guard let node = try? Yams.compose(yaml: before), Self.equivalent(node, previous) else { continue }
                    lines[mark.line - 1] = String(line.unicodeScalars[..<suffix.startIndex]) + flow + String(suffix[end...])
                    let candidate = lines.joined(separator: "\n")
                    if let parsed = try? Yams.compose(yaml: candidate), Self.equivalent(parsed, root) { return candidate }
                    lines[mark.line - 1] = line
                    break
                }
            }
        }
        if let first = oidc.first?.key.mark {
            let indent = first.column - 1
            let key = oidc.keys.first { $0.string == "uplink" }
            let start = (key?.mark?.line ?? first.line) - 1
            guard lines.indices.contains(start), lines[start].prefix(while: { $0 == " " }).count == indent else {
                return try Yams.serialize(node: root)
            }
            if let fields = oidc["uplink"]?.mapping, let next = update?.mapping,
               let candidate = try editFields(fields, to: next, lines: lines),
               let parsed = try? Yams.compose(yaml: candidate), Self.equivalent(parsed, root) { return candidate }

            var end = start
            if key != nil {
                end += 1
                while end < lines.count, !lines[end].trimmingCharacters(in: .whitespaces).isEmpty,
                      lines[end].prefix(while: { $0 == " " }).count > indent { end += 1 }
            }
            let entry = try update.map { try Yams.serialize(node: Node([(Node("uplink"), $0)])) } ?? ""
            let replacement = entry.split(separator: "\n").map { String(repeating: " ", count: indent) + $0 }
            lines.replaceSubrange(start..<end, with: replacement)
            let candidate = lines.joined(separator: "\n")

            if let parsed = try? Yams.compose(yaml: candidate), Self.equivalent(parsed, root) { return candidate }
        }
        return try Yams.serialize(node: root)
    }

    /// Edit individual entries in a block mapping so untouched fields retain their comments and spelling.
    private func editFields(_ fields: Node.Mapping, to next: Node.Mapping, lines source: [String]) throws -> String? {
        guard let first = fields.first?.key.mark,
              source[first.line - 1].prefix(while: { $0 == " " }).count == first.column - 1 else { return nil }
        var lines = source
        let indent = String(repeating: " ", count: first.column - 1)
        func entry(_ key: Node, _ value: Node) throws -> [String] {
            try Yams.serialize(node: Node([(key, value)])).split(separator: "\n").map { indent + $0 }
        }
        // Work backwards to keep the parser's source marks valid.
        for (key, old) in fields.reversed() where next[key] != old {
            guard let mark = key.mark, mark.column == first.column else { return nil }
            let start = mark.line - 1
            var end = start + 1
            while end < lines.count, lines[end].hasPrefix(indent + " "),
                  !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("#") { end += 1 }
            let replacement = try next[key].map { try entry(key, $0) } ?? []
            lines.replaceSubrange(start..<end, with: replacement)
        }
        let additions = try next.filter { fields[$0.key] == nil }.flatMap { try entry($0.key, $0.value) }
        lines.insert(contentsOf: additions, at: first.line - 1)
        return lines.joined(separator: "\n")
    }

    private static func equivalent(_ left: Node, _ right: Node) -> Bool {
        // Yams' Node equality compares the order of mapping pairs. A new uplink
        // can precede existing settings in the source while following them in the AST.
        if let a = left.mapping, let b = right.mapping {
            return a.count == b.count && a.allSatisfy { key, value in b[key].map { equivalent(value, $0) } == true }
        }
        return left == right
    }
}
