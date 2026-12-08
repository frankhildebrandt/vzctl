import SupervisorKit
import Foundation

enum VMUnitStateFilter: CaseIterable {
    case all, running, inactive

    func title(_ l: NativeLanguage) -> String {
        switch self {
        case .all: l("Alle", "All")
        case .running: l("Aktiv", "Running")
        case .inactive: l("Inaktiv", "Inactive")
        }
    }
}

extension VMUnit {
    var isRunning: Bool {
        active.lowercased() == "active" && ["running", "listening", "waiting"].contains(sub.lowercased())
    }
}

struct VMUnitInventory {
    let units: [VMUnit]
    private let runningCount: Int

    init(_ units: [VMUnit] = []) {
        self.units = units.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.name.localizedCompare(rhs.name) == .orderedAscending
        }
        runningCount = units.count(where: \.isRunning)
    }

    func count(_ filter: VMUnitStateFilter) -> Int {
        switch filter {
        case .all: units.count
        case .running: runningCount
        case .inactive: units.count - runningCount
        }
    }

    func matching(_ filter: VMUnitStateFilter, query: String) -> [VMUnit] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return units.filter { unit in
            if filter == .running && !unit.isRunning { return false }
            if filter == .inactive && unit.isRunning { return false }
            return term.isEmpty || unit.name.localizedCaseInsensitiveContains(term)
                || unit.description?.localizedCaseInsensitiveContains(term) == true
        }
    }
}
