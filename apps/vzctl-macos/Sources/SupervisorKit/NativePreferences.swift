import Foundation
import Observation

public enum NativeLanguage: String, CaseIterable, Sendable {
    case system, deDE, enUS
    public var usesGerman: Bool {
        self == .deDE || (self == .system && Locale.preferredLanguages.first?.lowercased().hasPrefix("de") == true)
    }
    public func callAsFunction(_ german: String, _ english: String) -> String { usesGerman ? german : english }
}

public enum NativeTheme: String, CaseIterable, Sendable {
    case system, light, dark, crt
    case hotPink = "hot-pink", businessGray = "business-gray"
}

@Observable @MainActor public final class NativePreferences {
    public static let key = "vzctl.ui.settings.v1"
    private let defaults: UserDefaults
    public var language: NativeLanguage { didSet { persist() } }
    public var theme: NativeTheme { didSet { persist() } }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.key) ?? [:]
        language = (stored["locale"] as? String).flatMap(NativeLanguage.init(rawValue:)) ?? .system
        theme = (stored["theme"] as? String).flatMap(NativeTheme.init(rawValue:)) ?? .system
    }

    private func persist() {
        defaults.set(["locale": language.rawValue, "theme": theme.rawValue], forKey: Self.key)
    }
}
