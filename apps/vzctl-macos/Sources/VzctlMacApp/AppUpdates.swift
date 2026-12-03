import Combine
import Foundation
import Sparkle

@MainActor
final class AppUpdates: ObservableObject {
    private let controller: SPUStandardUpdaterController?
    private var availability: AnyCancellable?
    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false

    var isConfigured: Bool { controller != nil }

    init(bundle: Bundle = .main) {
        guard bundle.bundleIdentifier == "dev.vzctl.ui",
              let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              URL(string: feed)?.scheme == "https",
              let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else {
            controller = nil
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil
        )
        self.controller = controller
        let updater = controller.updater
        automaticChecks = updater.automaticallyChecksForUpdates
        availability = updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.canCheck = value }
    }

    func check() {
        guard canCheck else { return }
        controller?.checkForUpdates(nil)
    }

    func setAutomaticChecks(_ enabled: Bool) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = enabled
        automaticChecks = updater.automaticallyChecksForUpdates
    }
}
