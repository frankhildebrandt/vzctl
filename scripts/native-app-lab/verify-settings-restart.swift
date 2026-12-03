import AppKit
import ApplicationServices

private func expectLanguage(_ window: AXUIElement, _ option: String, heading: String) throws {
    _ = try named(window, heading)
    let languages = try node(window, id: "settings.language")
    _ = try wait("settings.language selected segment '\(option)'") {
        find(languages) { segment in
            guard [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: {
                attribute(segment, $0) as? String == option
            }) else { return false }
            return (attribute(segment, kAXValueAttribute) as? NSNumber)?.boolValue == true ||
                attribute(segment, kAXSelectedAttribute) as? Bool == true
        }
    }
}

private func expectTheme(_ window: AXUIElement, _ option: String) throws {
    let picker = try node(window, id: "settings.theme")
    _ = try wait("settings.theme selected value '\(option)'") {
        attribute(picker, kAXValueAttribute) as? String == option ? picker : nil
    }
}

private func selectTheme(_ window: AXUIElement, _ option: String) throws {
    let picker = try node(window, id: "settings.theme")
    try press(picker)
    try press(named(picker, option)) { try expectTheme(window, option) }
}

@MainActor private func withSettingsWindow(_ url: URL, fixture: WireFixture, appleLanguage: String,
                                           check: (AXUIElement) throws -> Void) async throws -> pid_t {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = fixture.environment
    configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO",
                               "-AppleLanguages", "(\(appleLanguage))"]
    let (app, owned) = try await OwnedLabApp.open(url, configuration: configuration)
    defer { owned.closeAfterError() }
    let pid = app.processIdentifier
    do {
        let workspace = try window(AXUIElementCreateApplication(pid))
        // This project row is populated by the private socket on each launch.
        _ = try node(workspace, id: "workspace.project.fixture")
        try press(node(workspace, id: "nav.settings"))
        try check(workspace)
        try owned.close(grace: 5, requireNormalQuit: true)
    } catch { throw Failure("Settings PID \(pid), AppleLanguages=\(appleLanguage): \(error.localizedDescription)") }
    return pid
}

@MainActor func verifySettingsRestarts(_ url: URL, fixture: WireFixture) async throws {
    let first = try await withSettingsWindow(url, fixture: fixture, appleLanguage: "de") { window in
        try expectLanguage(window, "Systemstandard", heading: "OIDC-Host-Defaults")
        try expectTheme(window, "Systemstandard")
        let languages = try node(window, id: "settings.language")
        try press(named(languages, "English")) {
            try expectLanguage(window, "English", heading: "Host OIDC defaults")
        }
        try selectTheme(window, "Dark")
    }
    print("PID \(first): selected English and Dark with German system language, then quit normally.")

    let second = try await withSettingsWindow(url, fixture: fixture, appleLanguage: "de") { window in
        try expectLanguage(window, "English", heading: "Host OIDC defaults")
        try expectTheme(window, "Dark")
        try selectTheme(window, "System default")
        let languages = try node(window, id: "settings.language")
        try press(named(languages, "System default")) {
            try expectLanguage(window, "Systemstandard", heading: "OIDC-Host-Defaults")
        }
        try expectTheme(window, "Systemstandard")
    }
    print("PID \(second): restored English and Dark. System default showed German labels, then quit normally.")

    let third = try await withSettingsWindow(url, fixture: fixture, appleLanguage: "en") { window in
        try expectLanguage(window, "System default", heading: "Host OIDC defaults")
        try expectTheme(window, "System default")
    }
    guard Set([first, second, third]).count == 3 else { throw Failure("Expected three distinct app PIDs") }
    guard fixture.requests.allSatisfy({ $0.method == "GET" }) else { throw Failure("Settings sent a write to the supervisor") }
    print("PID \(third): restored both System default selections with English labels, then quit normally.")
}
