import Foundation
import Observation

@MainActor @Observable public final class RecentProjects {
    static let key = "vzctl.ui.projects.v1"
    public private(set) var projects: [RecentProject]
    private var relocated: [String: String]
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.key) ?? [:]
        let locations = stored["relocated"] as? [String: String] ?? [:]
        relocated = locations.filter { RecentProject.isAbsolutePath($0.key) && RecentProject.isAbsolutePath($0.value) }
        projects = (stored["projects"] as? [[String: Any]] ?? []).compactMap { row in
            guard let path = row["path"] as? String, RecentProject.isAbsolutePath(path),
                  let name = row["name"] as? String,
                  let openedAt = row["openedAt"] as? Int64 else { return nil }
            return RecentProject(path: path, name: name, openedAt: openedAt)
        }
    }

    /// The caller fully decodes the document before changing either local store.
    public func apply(_ profile: UIProfile, preferences: NativePreferences) {
        merge(profile.projects, locations: relocated)
        preferences.fillUnset(language: profile.language, theme: profile.theme)
    }

    public func remember(path: String, name: String, at date: Date = .now) {
        merge([RecentProject(path: path, name: name, openedAt: Int64(date.timeIntervalSince1970 * 1000))])
    }

    public var visitDates: [String: Date] {
        Dictionary(projects.map { ($0.path, Date(timeIntervalSince1970: Double($0.openedAt) / 1000)) },
                   uniquingKeysWith: max)
    }

    public func forget(path: String) {
        projects.removeAll { $0.path == path }
        relocated = relocated.filter { $0.key != path && $0.value != path }
        persist()
    }

    public func relocate(_ project: RecentProject, to folder: URL) throws {
        guard RecentProject.isAvailable(folder) else { throw ProjectReadError.invalidFolder }
        guard let current = projects.first(where: { $0.path == project.path }) else { return }
        let path = folder.path
        guard path != current.path else { return }
        // Keep old imports pointed at the user's latest choice, even after several moves.
        relocated.removeValue(forKey: path)
        for (alias, target) in relocated where target == current.path { relocated[alias] = path }
        relocated[current.path] = path
        merge([RecentProject(path: path, name: current.name, openedAt: current.openedAt)], removing: current.path)
    }

    private func merge(_ rows: [RecentProject], locations: [String: String] = [:], removing: String? = nil) {
        guard !rows.isEmpty else { return }
        var entries = Dictionary(projects.map { ($0.path, $0) }, uniquingKeysWith: { $0.openedAt >= $1.openedAt ? $0 : $1 })
        if let removing { entries.removeValue(forKey: removing) }
        for row in rows {
            let path = locations[row.path] ?? row.path
            if let existing = entries[path], existing.openedAt >= row.openedAt { continue }
            entries[path] = RecentProject(path: path, name: row.name, openedAt: row.openedAt)
        }
        let sorted = entries.values.sorted {
            $0.openedAt == $1.openedAt ? $0.path < $1.path : $0.openedAt > $1.openedAt
        }
        guard sorted != projects else { return }
        projects = sorted
        persist()
    }

    private func persist() {
        let stored: [[String: Any]] = projects.map { ["path": $0.path, "name": $0.name, "openedAt": $0.openedAt] }
        defaults.set(["projects": stored, "relocated": relocated], forKey: Self.key)
    }
}
