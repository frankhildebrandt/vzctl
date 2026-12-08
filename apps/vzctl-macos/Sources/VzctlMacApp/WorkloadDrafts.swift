import Foundation
import SupervisorKit

/// Text form of a declared container, as the editor sheet shows it.
struct ContainerDraft: Equatable {
    enum Source: Hashable { case image, dockerfile }

    var name = ""
    var source = Source.image
    var image = ""
    var context = ""
    var dockerfile = ""
    var target = ""
    var buildArgs = ""
    var ports = ""
    var env = ""
    var volumes = ""
    var restart = ""

    init() {}

    init(_ container: TopologyDocument.Container) {
        name = container.name
        image = container.image ?? ""
        if let build = container.build {
            source = .dockerfile
            context = build.context
            dockerfile = build.dockerfile ?? ""
            target = build.target ?? ""
            buildArgs = WorkloadText.pairs(build.args)
        }
        ports = container.ports.joined(separator: "\n")
        env = WorkloadText.pairs(container.env)
        volumes = container.volumes.joined(separator: "\n")
        restart = container.restart ?? ""
    }

    /// The container this draft declares; only the chosen source is kept.
    func container() throws -> TopologyDocument.Container {
        let build = source == .dockerfile
            ? TopologyDocument.ContainerBuild(context: WorkloadText.trimmed(context), dockerfile: WorkloadText.optional(dockerfile),
                                              target: WorkloadText.optional(target), args: try WorkloadText.pairs(buildArgs))
            : nil
        return TopologyDocument.Container(name: WorkloadText.trimmed(name), image: source == .image ? WorkloadText.trimmed(image) : nil,
                                          build: build, ports: WorkloadText.lines(ports), env: try WorkloadText.pairs(env),
                                          volumes: WorkloadText.lines(volumes), restart: WorkloadText.optional(restart))
    }
}

/// Text form of a Compose entry.
struct ComposeDraft: Equatable {
    var file = ""
    var profiles = ""
    var envFiles = ""
    var build = TopologyDocument.ComposeBuild.missing

    init() {}

    init(_ compose: TopologyDocument.ComposeFile) {
        file = compose.file
        profiles = compose.profiles.joined(separator: ", ")
        envFiles = compose.envFiles.joined(separator: "\n")
        build = compose.build
    }

    /// Profiles are separated by commas or spaces, env files by lines.
    var compose: TopologyDocument.ComposeFile {
        TopologyDocument.ComposeFile(file: WorkloadText.trimmed(file),
                                     profiles: profiles.split { $0 == "," || $0.isWhitespace }.map(String.init),
                                     envFiles: WorkloadText.lines(envFiles), build: build)
    }
}

/// Line and `KEY=VALUE` conversions shared by the drafts.
enum WorkloadText {
    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func optional(_ text: String) -> String? { trimmed(text).isEmpty ? nil : trimmed(text) }

    static func lines(_ text: String) -> [String] { text.split(whereSeparator: \.isNewline).map { trimmed(String($0)) }.filter { !$0.isEmpty } }

    static func pairs(_ values: [TopologyDocument.KeyValue]) -> String { values.map { $0.key + "=" + $0.value }.joined(separator: "\n") }

    static func pairs(_ text: String) throws -> [TopologyDocument.KeyValue] {
        try lines(text).map { line in
            guard let split = line.firstIndex(of: "="), split != line.startIndex else {
                throw NativeMessage("\(line): KEY=VALUE erwartet", "\(line): expected KEY=VALUE")
            }
            return .init(trimmed(String(line[..<split])), String(line[line.index(after: split)...]))
        }
    }

    /// Path relative to the stack folder when the file lies inside it, else absolute.
    static func stackPath(_ url: URL, in folder: String) -> String {
        let base = URL(fileURLWithPath: folder).standardizedFileURL.resolvingSymlinksInPath().path
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard path.hasPrefix(base + "/") else { return path }
        return String(path.dropFirst(base.count + 1))
    }
}
