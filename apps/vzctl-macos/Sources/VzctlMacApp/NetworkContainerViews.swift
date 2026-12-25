import Observation
import SupervisorKit
import SwiftUI

// Each project gets its own view identity, selection, confirmation and reads.
struct NetworkResourcesView: View {
    let project: SupervisorProject?
    let client: SupervisorClient
    var navigate: ((WorkspacePage) -> Void)?
    var openTopology: ((SupervisorProject) -> Void)?
    var body: some View {
        NetworkPage(project: project, client: client, navigate: navigate, openTopology: openTopology).id(project)
    }
}

struct ContainerResourcesView: View {
    @Environment(\.language) private var l
    let project: SupervisorProject?
    let client: SupervisorClient
    let terminals: TerminalDock
    /// A new value reads again and keeps the open container and running action.
    var refreshID = 0
    var navigate: ((WorkspacePage) -> Void)?
    var body: some View {
        if let project {
            ContainerPage(project: project, client: client, terminals: terminals, refreshID: refreshID, navigate: navigate).id(project)
        } else {
            ContentUnavailableView(l("Projekt auswählen", "Select a project"), systemImage: "shippingbox")
        }
    }
}

/// Polls one resource read every five seconds and serialises actions on it.
/// A newer read or action makes older read results stale.
@MainActor @Observable
final class ResourceFeed<Value: Sendable> {
    var value: Value?
    var readError: NativeMessage?
    var actionError: NativeMessage?
    var busy = false
    private var revision = 0

    /// Reads, then `wait`s, until cancelled; `wait` defaults to five seconds.
    func poll(_ read: () async throws -> Value, wait: () async -> Void = { try? await Task.sleep(for: .seconds(5)) }) async {
        while !Task.isCancelled {
            if !busy { await reload(read) }
            await wait()
        }
    }

    func reload(_ read: () async throws -> Value) async {
        revision += 1
        let current = revision
        do {
            let latest = try await read()
            guard !Task.isCancelled, revision == current else { return }
            value = latest
            readError = nil
        } catch {
            if !Task.isCancelled, revision == current { readError = NativeMessage(error) }
        }
    }

    func perform(_ action: () async throws -> Void, then read: () async throws -> Value) async {
        guard !busy else { return }
        busy = true
        revision += 1
        actionError = nil
        do { try await action() } catch { actionError = NativeMessage(error) }
        await reload(read)
        busy = false
    }
}

/// Read or action error of a resource page.
struct ResourceMessage: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let error: NativeMessage?
    var body: some View {
        if let error {
            Label(error.text(l), systemImage: "exclamationmark.triangle")
                .foregroundStyle(palette.warning).textSelection(.enabled).padding(.horizontal)
        }
    }
}
