import SwiftUI

extension View {
    /// Repeats `read` for as long as the view is on screen, so that changes made
    /// by the CLI, MCP or another window show up without a manual refresh.
    func polling(id: some Hashable & Sendable = 0, every interval: Duration = .seconds(5), _ read: @escaping () async -> Void) -> some View {
        task(id: id) {
            while !Task.isCancelled {
                await read()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }
}
