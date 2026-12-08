// Windowless companion to the AX check. Each phase runs in a new process.
import Foundation

@main private struct ProbeSettings {
    @MainActor static func main() {
        let prefix = "dev.vzctl.fixture."
        guard let domain = Bundle.main.bundleIdentifier, domain.hasPrefix(prefix),
              UUID(uuidString: String(domain.dropFirst(prefix.count))) != nil else {
            fail("Expected a disposable lab bundle")
        }
        let prefs = NativePreferences()
        func expect(_ language: NativeLanguage, _ theme: NativeTheme, text: String) {
            let actual = prefs.language("Deutsch", "English")
            guard prefs.language == language, prefs.theme == theme, actual == text else {
                fail("Expected \(language)/\(theme)/\(text), got \(prefs.language)/\(prefs.theme)/\(actual)")
            }
        }

        switch CommandLine.arguments.last {
        case "choose":
            expect(.system, .system, text: "Deutsch")
            prefs.language = .enUS
            prefs.theme = .dark
        case "restore":
            expect(.enUS, .dark, text: "English")
            prefs.theme = .system
            prefs.language = .system
            expect(.system, .system, text: "Deutsch")
        case "follow":
            expect(.system, .system, text: "English")
        default: fail("Expected choose, restore or follow")
        }
        print("PID \(getpid()): \(prefs.language), \(prefs.theme), \(prefs.language("Deutsch", "English"))")
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
