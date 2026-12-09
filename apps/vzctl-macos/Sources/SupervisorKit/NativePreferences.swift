import Foundation
import Observation

public enum NativeLanguage: String, CaseIterable, Sendable {
    case system, deDE, enUS

    public var usesGerman: Bool {
        self == .deDE || (self == .system && Self.preferred(for: Locale.preferredLanguages) == .deDE)
    }

    public var locale: Locale { Locale(identifier: self("de-DE", "en-US")) }

    public func callAsFunction(_ german: String, _ english: String) -> String { usesGerman ? german : english }

    static func preferred(for languages: [String]) -> Self {
        Bundle.preferredLocalizations(from: ["en", "de"], forPreferences: languages).first == "de" ? .deDE : .enUS
    }
}

public enum NativeTheme: String, CaseIterable, Sendable {
    case system, light, dark, crt
    case hotPink = "hot-pink", businessGray = "business-gray"
}

@Observable @MainActor public final class NativePreferences {
    public static let key = "vzctl.ui.settings.v1"
    private let defaults: UserDefaults
    private static let selectionKey = "vzctl.ui.settings.selected.v1"
    @ObservationIgnored private var selected: Set<String>
    public var language: NativeLanguage { didSet { persist(selection: "locale") } }
    public var theme: NativeTheme { didSet { persist(selection: "theme") } }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.key) ?? [:]
        let savedLanguage = (stored["locale"] as? String).flatMap(NativeLanguage.init(rawValue:))
        let savedTheme = (stored["theme"] as? String).flatMap(NativeTheme.init(rawValue:))
        language = savedLanguage ?? .system
        theme = savedTheme ?? .system
        // Older versions wrote both fields on every edit. Preserve every valid
        // stored value, including an explicit system choice, when upgrading.
        if let fields = defaults.stringArray(forKey: Self.selectionKey) {
            selected = Set(fields)
        } else {
            selected = []
            if savedLanguage != nil { selected.insert("locale") }
            if savedTheme != nil { selected.insert("theme") }
        }
    }

    func fillUnset(language: NativeLanguage?, theme: NativeTheme?) {
        if let language, !selected.contains("locale") { self.language = language }
        if let theme, !selected.contains("theme") { self.theme = theme }
    }

    private func persist(selection: String) {
        selected.insert(selection)
        defaults.set(selected.sorted(), forKey: Self.selectionKey)
        defaults.set(["locale": language.rawValue, "theme": theme.rawValue], forKey: Self.key)
    }
}
