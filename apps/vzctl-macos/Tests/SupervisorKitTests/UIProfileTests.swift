import Foundation
import Testing
@testable import SupervisorKit

private let row = #"{"path":"/Stapel/Grün 😀","name":" Grün 😀 ","openedAt":9007199254740991}"#
private func document(_ rows: String = "", settings: String = "{}", version: String = "1") -> Data {
    Data("{\"version\":\(version),\"projects\":[\(rows)],\"settings\":\(settings)}\n".utf8)
}

@Test func profileReadsOnlyItsUTF8WireContract() throws {
    let extra = #","id":"legacy","password":"ignored""#
    let data = document(String(row.dropLast()) + extra + "}", settings: #"{"locale":"enUS","theme":"crt","token":"ignored"}"#)
    let profile = try UIProfile.decode(data)
    #expect(profile.projects == [RecentProject(path: "/Stapel/Grün 😀", name: " Grün 😀 ", openedAt: 9_007_199_254_740_991)])
    #expect(profile.language == .enUS && profile.theme == .crt)
    let nextLineName = try UIProfile.decode(document(#"{"path":"/","name":"\u0085","openedAt":0}"#))
    #expect(nextLineName.projects.first?.name == "\u{85}")
    for locale in ["deDE", "enUS"] {
        for theme in ["light", "dark", "crt", "hot-pink", "business-gray"] {
            let profile = try UIProfile.decode(document(settings: "{\"locale\":\"\(locale)\",\"theme\":\"\(theme)\"}"))
            #expect(profile.language?.rawValue == locale && profile.theme?.rawValue == theme)
        }
    }
}

@Test func profileRejectsBadFieldsEvenAfterValidRows() throws {
    for field in [#"{"path":"relative","name":"p","openedAt":1}"#, #"{"path":"/x\u0000","name":"p","openedAt":1}"#,
                  #"{"path":"/x","name":"\t ","openedAt":1}"#, #"{"path":"/x","name":"a\u0000","openedAt":1}"#,
                  #"{"path":"/x","name":"\ufeff","openedAt":1}"#,
                  #"{"path":"/x","openedAt":1}"#, #"{"path":"/x","name":"p"}"#, "null"] {
        #expect(throws: ProfileError.invalidProject) { try UIProfile.decode(document(row + "," + field)) }
    }
    for value in ["-1", "1.1", "9007199254740991.1", "9007199254740992", "true", #""1""#, "null"] {
        #expect(throws: ProfileError.invalidProject) {
            try UIProfile.decode(document(row.replacingOccurrences(of: "9007199254740991", with: value)))
        }
    }
    for settings in ["[]", "null", #"{"locale":null}"#, #"{"theme":null}"#, #"{"locale":"system"}"#,
                     #"{"theme":"system"}"#, #"{"theme":"blue"}"#, #"{"locale":"frFR"}"#] {
        #expect(throws: ProfileError.invalidSettings) { try UIProfile.decode(document(row, settings: settings)) }
    }
    for version in [0, -1, 2, 34] {
        #expect(throws: ProfileError.unsupportedVersion(Int64(version))) {
            try UIProfile.decode(Data("{\"version\":\(version)}".utf8))
        }
    }
    for version in ["null", #""1""#, "false", "1.5"] {
        #expect(throws: ProfileError.invalidVersion) { try UIProfile.decode(document(version: version)) }
    }
    for data in [Data(), Data("{".utf8), document() + Data([255]), Data(#"{"version":1,"projects":[],"settings":{},}"#.utf8),
                 Data(#"{"version":1,"projects":[],"settings":{},"unknown":1.2.3}"#.utf8),
                 Data(#"{"version":1,"projects":[],"settings":{"extra":"\z"}}"#.utf8),
                 document(#"{"path":"/x","name":"\udc00","openedAt":1}"#), Data(#"{"version":1,"projects":[],}"#.utf8), Data(#"{"version":1,"settings":{}}"#.utf8),
                 Data(#"{"projects":[],"settings":{}}"#.utf8), Data(#"{"version":1,"projects":[]}"#.utf8),
                 String(decoding: document(), as: UTF8.self).data(using: .utf16LittleEndian)!] {
        #expect(throws: ProfileError.self) { try UIProfile.decode(data) }
    }
}

@Test func profileFileLimitCountsEveryByteIncludingLF() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    var data = document()
    data.append(Data(repeating: 32, count: UIProfile.maxBytes - data.count - 1))
    data.append(10)
    try data.write(to: file)
    #expect(try UIProfile.read(from: file).projects.isEmpty)
    data.append(10)
    try data.write(to: file)
    #expect(throws: ProfileError.tooLarge) { try UIProfile.read(from: file) }
}

@Test @MainActor func importMergesTheWholeHistoryAndPreservesNativeChoicesAcrossRelaunch() throws {
    let domain = "dev.vzctl.fixture." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let recent = RecentProjects(defaults: defaults)
    let preferences = NativePreferences(defaults: defaults)
    recent.apply(try UIProfile.decode(document()), preferences: preferences)
    #expect((defaults.persistentDomain(forName: domain) ?? [:]).isEmpty)

    preferences.theme = .system
    recent.remember(path: "/native", name: "Native", at: Date(timeIntervalSince1970: 20))
    recent.remember(path: "/changed", name: "Before", at: Date(timeIntervalSince1970: 5))
    var rows = (0..<800).map { "{\"path\":\"/\($0)\",\"name\":\"Imported\",\"openedAt\":1}" }
    rows += [#"{"path":"/native","name":"Older","openedAt":1}"#, #"{"path":"/changed","name":"After","openedAt":20000}"#,
             #"{"path":"/changed","name":"Same time","openedAt":20000}"#]
    let profile = try UIProfile.decode(document(rows.joined(separator: ","), settings: #"{"locale":"deDE","theme":"crt"}"#))
    recent.apply(profile, preferences: preferences)
    #expect(recent.projects.count == 802)
    #expect(recent.projects.prefix(2).map(\.name) == ["After", "Native"])
    #expect(preferences.language == .deDE && preferences.theme == .system)
    preferences.language = .enUS
    let reloaded = RecentProjects(defaults: defaults)
    let settings = NativePreferences(defaults: defaults)
    let original = try #require(defaults.persistentDomain(forName: domain)) as NSDictionary
    reloaded.apply(profile, preferences: settings)
    #expect(reloaded.projects == recent.projects)
    #expect(settings.language == .enUS && settings.theme == .system)
    for invalid in [document(version: "2"), document(row + ",null"), document(row, settings: #"{"theme":null}"#)] {
        #expect(throws: ProfileError.self) { reloaded.apply(try UIProfile.decode(invalid), preferences: settings) }
    }
    #expect(original.isEqual(to: defaults.persistentDomain(forName: domain) ?? [:]))
    #expect(defaults.persistentDomain(forName: domain)?["AppleLanguages"] == nil)
}

@Test @MainActor func importsFillPartialPreferencesAndRespectExistingV124Values() throws {
    let domain = "dev.vzctl.fixture." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let recent = RecentProjects(defaults: defaults)
    let first = NativePreferences(defaults: defaults)
    recent.apply(try UIProfile.decode(document(settings: #"{"locale":"deDE"}"#)), preferences: first)
    let second = NativePreferences(defaults: defaults)
    recent.apply(try UIProfile.decode(document(settings: #"{"theme":"hot-pink","locale":"enUS"}"#)), preferences: second)
    #expect(second.theme == .hotPink && second.language == .deDE)
    defaults.removePersistentDomain(forName: domain)
    defaults.set(["theme": "system", "locale": "enUS"], forKey: NativePreferences.key)
    let older = NativePreferences(defaults: defaults)
    recent.apply(try UIProfile.decode(document(settings: #"{"theme":"dark","locale":"deDE"}"#)), preferences: older)
    #expect(older.theme == .system && older.language == .enUS)
}

@Test @MainActor func relocationRemainsLocalAndSurvivesReimport() throws {
    let domain = "dev.vzctl.fixture." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let config = root.appending(path: "hypernetwork.config.yaml")
    let profile = try UIProfile.decode(document(row))
    let recent = RecentProjects(defaults: defaults), settings = NativePreferences(defaults: defaults)
    recent.apply(profile, preferences: settings)
    let missing = try #require(recent.projects.first)
    #expect(throws: ProjectReadError.invalidFolder) { try recent.relocate(missing, to: root) }
    #expect(recent.projects == [missing])
    let original = Data("spec: {}\n".utf8)
    try original.write(to: config)
    try recent.relocate(missing, to: root)
    let restored = RecentProjects(defaults: defaults)
    restored.apply(profile, preferences: settings)
    #expect(restored.projects == [RecentProject(path: root.path, name: missing.name, openedAt: missing.openedAt)])
    #expect(try Data(contentsOf: config) == original)
}

@Test @MainActor func restoringRecentProjectsSkipsMissingPathsAndInvalidRelocations() throws {
    let domain = "dev.vzctl.fixture." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let missingFolder = "/lab/moved"
    let rows: [[String: Any]] = [
        ["name": "No path", "openedAt": 1],
        ["path": "", "name": "Empty path", "openedAt": 2],
        ["path": "relative", "name": "Relative path", "openedAt": 3],
        ["path": missingFolder, "name": "Moved project", "openedAt": 4],
    ]
    defaults.set(["projects": rows, "relocated": [missingFolder: ""]], forKey: RecentProjects.key)

    let recent = RecentProjects(defaults: defaults)
    #expect(recent.projects.map(\.path) == [missingFolder])
    let profile = try UIProfile.decode(document(#"{"path":"/lab/moved","name":"Imported","openedAt":5}"#))
    recent.apply(profile, preferences: NativePreferences(defaults: defaults))
    #expect(recent.projects == [RecentProject(path: missingFolder, name: "Imported", openedAt: 5)])
}
