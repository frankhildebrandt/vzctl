import Foundation

public enum ProfileError: Error, Equatable {
    case unreadable, tooLarge, invalidJSON, invalidVersion, unsupportedVersion(Int64), invalidProject, invalidSettings
}

public struct RecentProject: Equatable, Identifiable, Sendable {
    public let path: String
    public let name: String
    public let openedAt: Int64
    public var id: String { path }

    static func isAbsolutePath(_ path: String) -> Bool {
        path.utf8.first == UInt8(ascii: "/") && !path.utf8.contains(0)
    }

    public static func isAvailable(_ folder: URL) -> Bool {
        guard folder.isFileURL else { return false }
        let config = folder.appending(path: "hypernetwork.config.yaml").resolvingSymlinksInPath()
        return (try? config.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}

public struct UIProfile: Decodable, Sendable {
    public static let maxBytes = 4 * 1024 * 1024
    public let projects: [RecentProject]
    public let language: NativeLanguage?
    public let theme: NativeTheme?

    private enum Keys: CodingKey { case version, projects, settings }
    private enum Settings: CodingKey { case locale, theme }
    private enum Project: CodingKey { case path, name, openedAt }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        guard let version = try? fields.decode(Decimal.self, forKey: .version) else { throw ProfileError.invalidVersion }
        guard version == 1 else {
            let number = NSDecimalNumber(decimal: version).int64Value
            guard Decimal(number) == version else { throw ProfileError.invalidVersion }
            throw ProfileError.unsupportedVersion(number)
        }

        do {
            var rows = try fields.nestedUnkeyedContainer(forKey: .projects)
            var projects = [RecentProject]()
            while !rows.isAtEnd {
                let row = try rows.nestedContainer(keyedBy: Project.self)
                let path = try row.decode(String.self, forKey: .path)
                let name = try row.decode(String.self, forKey: .name)
                let time = try row.decode(Decimal.self, forKey: .openedAt)
                // Match String.trim() in the exporting webview.
                let blankName = name.unicodeScalars.allSatisfy {
                    ($0.properties.isWhitespace && $0.value != 0x85) || $0.value == 0xFEFF
                }
                guard RecentProject.isAbsolutePath(path), !name.utf8.contains(0), !blankName,
                      time >= 0, time <= 9_007_199_254_740_991 else { throw ProfileError.invalidProject }
                let millis = NSDecimalNumber(decimal: time).int64Value
                guard Decimal(millis) == time else { throw ProfileError.invalidProject }
                projects.append(RecentProject(path: path, name: name, openedAt: millis))
            }
            self.projects = projects
        } catch { throw ProfileError.invalidProject }

        do {
            let settings = try fields.nestedContainer(keyedBy: Settings.self, forKey: .settings)
            if settings.contains(.locale) {
                guard let value = try NativeLanguage(rawValue: settings.decode(String.self, forKey: .locale)),
                      value != .system else { throw ProfileError.invalidSettings }
                language = value
            } else { language = nil }
            if settings.contains(.theme) {
                guard let value = try NativeTheme(rawValue: settings.decode(String.self, forKey: .theme)),
                      value != .system else { throw ProfileError.invalidSettings }
                theme = value
            } else { theme = nil }
        } catch { throw ProfileError.invalidSettings }
    }

    public static func read(from url: URL) throws -> Self {
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? FileHandle(forReadingFrom: url) else { throw ProfileError.unreadable }
        defer { try? file.close() }
        var data = Data()
        do {
            while let part = try file.read(upToCount: maxBytes + 1 - data.count), !part.isEmpty {
                data.append(part)
                guard data.count <= maxBytes else { throw ProfileError.tooLarge }
            }
        } catch let error as ProfileError { throw error }
        catch { throw ProfileError.unreadable }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw ProfileError.tooLarge }
        guard String(validating: data, as: UTF8.self) != nil, !data.contains(0),
              !hasTrailingComma(data) else { throw ProfileError.invalidJSON }
        do {
            // JSONDecoder skips parsing the values of unknown keys. Check those
            // values for JSON syntax before decoding the supported fields.
            _ = try JSONSerialization.jsonObject(with: data)
            return try JSONDecoder().decode(Self.self, from: data)
        }
        catch let error as ProfileError { throw error }
        catch { throw ProfileError.invalidJSON }
    }

    // Foundation accepts trailing commas even when JSON5 is disabled.
    private static func hasTrailingComma(_ data: Data) -> Bool {
        var inString = false, escaped = false, comma = false
        for byte in data {
            if inString {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { inString = false }
            } else {
                switch byte {
                case 9, 10, 13, 32: continue
                case UInt8(ascii: ","): comma = true
                case UInt8(ascii: "]"), UInt8(ascii: "}"):
                    if comma { return true }
                    comma = false
                default:
                    inString = byte == UInt8(ascii: "\"")
                    comma = false
                }
            }
        }
        return false
    }
}
