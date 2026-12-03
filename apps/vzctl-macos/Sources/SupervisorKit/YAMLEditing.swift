import Foundation

enum YAMLEdit: Equatable, Sendable {
    case set(YAMLPath, YAMLValue)
    case remove(YAMLPath)
    case rename(YAMLPath, to: String)
    case insert(YAMLPath, index: Int, YAMLValue)
    /// New order as indices into the current sequence.
    case reorder(YAMLPath, [Int])

    var isReorder: Bool { if case .reorder = self { true } else { false } }
}

extension YAMLValue {
    var isCollection: Bool {
        switch self {
        case .sequence, .mapping: true
        default: false
        }
    }

    var isEmptyCollection: Bool {
        switch self {
        case .sequence(let items): items.isEmpty
        case .mapping(let fields): fields.isEmpty
        default: false
        }
    }

    var isScalarList: Bool { items?.allSatisfy { !$0.isCollection } ?? false }

    func value(at path: YAMLPath) -> YAMLValue? {
        path.reduce(self as YAMLValue?) { value, step in
            switch (value, step) {
            case let (.mapping(fields), .key(key)): fields.first { $0.key == key }?.value
            case let (.sequence(items), .index(index)): items.indices.contains(index) ? items[index] : nil
            default: nil
            }
        }
    }

    func applying(_ edit: YAMLEdit) throws -> YAMLValue {
        switch edit {
        case let .set(path, value): try changing(path) { _ in value }
        case let .remove(path): try changing(path) { _ in nil }
        case let .rename(path, key):
            try changing(path.dropLast()) { value in
                guard case var .mapping(fields) = value, case let .key(old) = path.last,
                      let index = fields.firstIndex(where: { $0.key == old }), !fields.contains(where: { $0.key == key })
                else { throw YAMLDocumentError.unsafeEdit("path") }
                fields[index].key = key
                return .mapping(fields)
            }
        case let .insert(path, index, item):
            try changing(path) { value in
                guard value != nil, value != .null else { return .sequence([item]) }
                guard case var .sequence(items) = value, index <= items.count else { throw YAMLDocumentError.unsafeEdit("path") }
                items.insert(item, at: index)
                return .sequence(items)
            }
        case let .reorder(path, order):
            try changing(path) { value in
                guard case let .sequence(items) = value, order.sorted() == Array(items.indices) else { throw YAMLDocumentError.unsafeEdit("path") }
                return .sequence(order.map { items[$0] })
            }
        }
    }

    private func changing(_ path: YAMLPath, _ change: (YAMLValue?) throws -> YAMLValue?) throws -> YAMLValue {
        guard let step = path.first else {
            guard let value = try change(self) else { throw YAMLDocumentError.unsafeEdit("path") }
            return value
        }
        let rest = Array(path.dropFirst())
        func next(_ child: YAMLValue?) throws -> YAMLValue? {
            if rest.isEmpty { return try change(child) }
            return try (child ?? .null).changing(rest, change)
        }
        switch (self, step) {
        case let (.mapping(fields), .key(key)):
            var fields = fields
            if let index = fields.firstIndex(where: { $0.key == key }) {
                if let value = try next(fields[index].value) { fields[index].value = value } else { fields.remove(at: index) }
            } else if let value = try next(nil) { fields.append(.init(key, value)) }
            return .mapping(fields)
        case let (.null, .key(key)):
            guard let value = try next(nil) else { return self }
            return .mapping([.init(key, value)])
        case let (.sequence(items), .index(index)) where items.indices.contains(index):
            var items = items
            if let value = try next(items[index]) { items[index] = value } else { items.remove(at: index) }
            return .sequence(items)
        default: throw YAMLDocumentError.unsafeEdit("path")
        }
    }
}

extension YAMLDocument {
    func setting(_ path: YAMLPath, _ value: YAMLValue) throws -> YAMLDocument {
        // Missing parents are created together with their first value.
        for count in path.indices.dropFirst() {
            let prefix = Array(path.prefix(count))
            guard self.value(at: prefix) == nil else { continue }
            let nested = try YAMLValue.null.applying(.set(Array(path.dropFirst(count)), value))
            return try applying(.set(prefix, nested))
        }
        return try merging(path, value)
    }

    func removing(_ path: YAMLPath) throws -> YAMLDocument {
        value(at: path) == nil ? self : try applying(.remove(path))
    }

    /// Rewrites only the parts of a value that differ.
    private func merging(_ path: YAMLPath, _ new: YAMLValue) throws -> YAMLDocument {
        guard let old = value(at: path), let node = node(at: path) else { return try applying(.set(path, new)) }
        guard old != new else { return self }
        if case .alias = node.kind { return try applying(.set(path, new)) }
        switch (old, new) {
        case let (.mapping(before), .mapping(after)) where !before.isEmpty && !after.isEmpty:
            var document = self
            for field in after { document = try document.merging(path + [.key(field.key)], field.value) }
            for field in before where new[field.key] == nil { document = try document.applying(.remove(path + [.key(field.key)])) }
            return document
        case let (.sequence(before), .sequence(after)) where !before.isEmpty && !after.isEmpty:
            return try mergingSequence(path, before, after)
        default: return try applying(.set(path, new))
        }
    }

    private func mergingSequence(_ path: YAMLPath, _ old: [YAMLValue], _ new: [YAMLValue]) throws -> YAMLDocument {
        var match: [Int?] = new.map { _ in nil }
        var free = Set(old.indices)
        func pair(_ matches: (YAMLValue, YAMLValue) -> Bool) {
            for index in new.indices where match[index] == nil {
                guard let candidate = free.sorted().first(where: { matches(old[$0], new[index]) }) else { continue }
                match[index] = candidate
                free.remove(candidate)
            }
        }
        pair { $0 == $1 }
        pair { $0["name"] != nil && $0["name"] == $1["name"] }
        pair { ($0.fields == nil) == ($1.fields == nil) && ($0.items == nil) == ($1.items == nil) }
        // At least one item stays, so the sequence keeps its place and style.
        var document = self
        if free.count == old.count { return try applying(.set(path, .sequence(new))) }
        var remaining = Array(old.indices)
        for index in free.sorted(by: >) {
            document = try document.applying(.remove(path + [.index(index)]))
            remaining.remove(at: index)
        }
        let kept = match.compactMap { $0 }
        let order = kept.map { remaining.firstIndex(of: $0)! }
        if order != Array(order.indices) { document = try document.applying(.reorder(path, order)) }
        for (index, source) in match.enumerated() {
            document = source == nil ? try document.applying(.insert(path, index: index, new[index]))
                : try document.merging(path + [.index(index)], new[index])
        }
        return document
    }
}

enum YAMLEmitter {
    /// Conventions found in the existing document.
    struct Style {
        var step = 2
        var indentsSequences = true
        var inlineLists = false
    }

    static func scalar(_ value: YAMLValue, quote: Unicode.Scalar?, flow: Bool) throws -> String {
        switch value {
        case .null: return "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .string(let text):
            if quote == "'", !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
            }
            return quote == "\"" || !isPlain(text) ? quoted(text) : text
        case .sequence, .mapping: throw YAMLDocumentError.unsafeEdit("scalar")
        }
    }

    /// Plain in YAML 1.1 and 1.2: the CLI and the daemon use different readers.
    private static func isPlain(_ text: String) -> Bool {
        guard text.range(of: #"^[A-Za-z0-9_./$~][A-Za-z0-9_./@+$~-]*(:[A-Za-z0-9_./@+$~-]+)*$"#, options: .regularExpression) != nil,
              case .string = YAMLDocument.scalar(text, plain: true),
              !["yes", "no", "on", "off", "y", "n", "~", "."].contains(text.lowercased()) else { return false }
        return text.range(of: #"^[0-9][0-9_]*([.:][0-9_]*)?$|^[0-9]+(:[0-9]+)+|^0[xob]|^[0-9]{4}-[0-9]|^\.(inf|nan)$|^[0-9.]+[eE]"#,
                          options: [.regularExpression, .caseInsensitive]) == nil
    }

    private static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case let scalar where scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || [0x2028, 0x2029, 0xFEFF].contains(scalar.value):
                result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    static func flow(_ value: YAMLValue) throws -> String {
        switch value {
        case .sequence(let items): return "[" + (try items.map(flow)).joined(separator: ", ") + "]"
        case .mapping(let fields):
            if fields.isEmpty { return "{}" }
            return "{ " + (try fields.map { try scalar(.string($0.key), quote: nil, flow: true) + ": " + flow($0.value) }).joined(separator: ", ") + " }"
        default: return try scalar(value, quote: nil, flow: true)
        }
    }

    static func block(_ value: YAMLValue, indent: Int, style: Style) throws -> [String] {
        switch value {
        case .sequence(let items) where !items.isEmpty:
            return try items.flatMap { try item($0, indent: indent, style: style) }
        case .mapping(let fields) where !fields.isEmpty:
            return try fields.flatMap {
                try entry(try scalar(.string($0.key), quote: nil, flow: false), $0.value, indent: indent, style: style)
            }
        default: return [String(repeating: " ", count: indent) + (try flow(value))]
        }
    }

    static func entry(_ key: String, _ value: YAMLValue, indent: Int, style: Style) throws -> [String] {
        let start = String(repeating: " ", count: indent) + key + ":"
        if !value.isCollection || value.isEmptyCollection || style.inlineLists && value.isScalarList {
            return [start + " " + (try flow(value))]
        }
        let offset = value.items == nil || style.indentsSequences ? style.step : 0
        return [start] + (try block(value, indent: indent + offset, style: style))
    }

    static func item(_ value: YAMLValue, indent: Int, style: Style) throws -> [String] {
        let dash = String(repeating: " ", count: indent) + "- "
        guard value.isCollection, !value.isEmptyCollection else { return [dash + (try flow(value))] }
        var lines = try block(value, indent: indent + 2, style: style)
        lines[0] = dash + lines[0].dropFirst(indent + 2)
        return lines
    }
}
