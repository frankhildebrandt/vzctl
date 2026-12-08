import Foundation

extension StackStatus.Health {
    public func dashboardWarning(_ l: NativeLanguage) -> String? {
        guard let health = summary.health, health == "critical" || health == "degraded" else { return nil }
        let critical = health == "critical"
        let warnings = warnings ?? []
        // A single legacy warning can be attributed to the summary even without a severity.
        let cause = warnings.first {
            ($0.severity == health || (warnings.count == 1 && $0.severity == nil)) &&
                !$0.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let cause else {
            return critical ? l("Kritischer Dienstzustand", "Critical service health")
                            : l("Dienstzustand eingeschränkt", "Degraded service health")
        }
        let severity = critical ? l("Kritisch", "Critical") : l("Eingeschränkt", "Degraded")
        return severity + " · " + cause.displayMessage(l)
    }
}

public struct DashboardCounts: Sendable {
    public struct Machines: Sendable {
        public let total, active: Int
    }
    public let machines: Result<Machines, any Error>
    public let networks: Result<Int, any Error>
    public let images: Result<Int, any Error>
}

public struct RecentDashboardProject: Identifiable, Sendable {
    public var id: String { project.id }
    public let project: SupervisorProject
    public let openedAt: Date?

    /// Prefer the newest known visit, preserving registry order for ties or old entries without dates.
    public static func latest(_ projects: [SupervisorProject], localOpenedAt: [String: Date]) -> [Self] {
        let entries = projects.map { project in
            let registered = project.openedAt.flatMap { try? Date($0, strategy: .iso8601) }
            let latest = [registered, localOpenedAt[project.path]].compactMap { $0 }.max()
            return Self(project: project, openedAt: latest)
        }
        return Array(entries.sorted {
            ($0.openedAt ?? .distantPast) > ($1.openedAt ?? .distantPast)
        }.prefix(5))
    }
}

public enum ProjectForgetError: Error {
    case registryChanged
}

extension SupervisorClient {
    public func dashboardCounts() async -> DashboardCounts {
        async let machines = dashboardResult {
            let rows = try await listVMs(project: nil)
            return DashboardCounts.Machines(total: rows.count, active: rows.count {
                $0.state == "running" || $0.state == "starting"
            })
        }
        async let images = dashboardResult {
            try await get("/v1/images", as: ImageInventory.self).images.count
        }
        async let networks = dashboardResult { try await networkCount() }
        return await DashboardCounts(machines: machines, networks: networks, images: images)
    }

    public func forgetProject(_ project: SupervisorProject) async throws {
        let route = "/v1/stacks/" + Self.segment(project.id)
        do {
            // A second window can remove or replace this registration while the dialog is open.
            let current = try await get(route, as: SupervisorProject.self)
            guard current.id == project.id, current.path == project.path else { throw ProjectForgetError.registryChanged }
            guard case .empty = try await request(.delete, path: route) else {
                throw SupervisorProtocolError.unexpectedResponse
            }
        } catch let error as SupervisorAPIError where error.status == 404 {
            // Forgetting an already-removed registration still clears the corresponding local MRU entry.
        }
    }
}

private func dashboardResult<T: Sendable>(_ read: @Sendable () async throws -> T) async -> Result<T, any Error> {
    do { return .success(try await read()) } catch { return .failure(error) }
}
