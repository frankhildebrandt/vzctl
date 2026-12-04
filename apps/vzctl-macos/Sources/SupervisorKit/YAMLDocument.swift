internal import CYaml
import Foundation

/// Resolved content of a YAML document. Mapping order carries no meaning.
indirect enum YAMLValue: Equatable, Sendable {
    case null, bool(Bool), int(Int), double(Double), string(String)
    case sequence([YAMLValue])
    case mapping([Field])

    struct Field: Equatable, Sendable {
        var key: String
        var value: YAMLValue
        init(_ key: String, _ value: YAMLValue) { self.key = key; self.value = value }
    }

    static func == (left: YAMLValue, right: YAMLValue) -> Bool {
        switch (left, right) {
        case (.null, .null): true
        case let (.bool(a), .bool(b)): a == b
        case let (.int(a), .int(b)): a == b
        case let (.double(a), .double(b)): a == b
        case let (.string(a), .string(b)): a == b
        case let (.sequence(a), .sequence(b)): a == b
        case let (.mapping(a), .mapping(b)):
            a.count == b.count && a.allSatisfy { field in b.contains { $0.key == field.key && $0.value == field.value } }
        default: false
        }
    }

    subscript(key: String) -> YAMLValue? {
        guard case let .mapping(fields) = self else { return nil }
        return fields.first { $0.key == key }?.value
    }

    var fields: [Field]? { if case let .mapping(fields) = self { fields } else { nil } }
    var items: [YAMLValue]? { if case let .sequence(items) = self { items } else { nil } }
    var string: String? { if case let .string(text) = self { text } else { nil } }
    var bool: Bool? { if case let .bool(flag) = self { flag } else { nil } }
    var int: Int? { if case let .int(number) = self { number } else { nil } }

    static func strings(_ values: [String]) -> YAMLValue { .sequence(values.map(YAMLValue.string)) }
}

enum YAMLStep: Hashable, Sendable, ExpressibleByStringLiteral {
    case key(String), index(Int)
    init(stringLiteral value: String) { self = .key(value) }
}

typealias YAMLPath = [YAMLStep]

enum YAMLDocumentError: Error, Equatable {
    case syntax(line: Int)
    case multipleDocuments, unsupportedKey, duplicateKey(String)
    /// The edit cannot be written without touching unrelated content.
    case unsafeEdit(String)
}

/// Source text plus the exact character range of every node. libyaml counts
/// Unicode scalars, so all offsets index into `scalars`.
struct YAMLDocument: Sendable {
    final class Node: Sendable {
        enum Kind: Sendable {
            case scalar(String, plain: Bool, block: Bool)
            case sequence([Node], flow: Bool)
            case mapping([(key: Node, value: Node)], flow: Bool)
            case alias(String)
        }
        let kind: Kind
        let anchor, tag: String?
        /// Includes anchor and tag. `end` follows the last content character.
        let start, end: Int

        init(_ kind: Kind, anchor: String?, tag: String?, start: Int, end: Int) {
            self.kind = kind
            self.anchor = anchor
            self.tag = tag
            self.start = start
            self.end = end
        }

        var isCollection: Bool {
            switch kind {
            case .sequence, .mapping: true
            default: false
            }
        }
        var isFlow: Bool {
            switch kind {
            case .sequence(_, let flow), .mapping(_, let flow): flow
            default: false
            }
        }
        var isEmptyCollection: Bool {
            switch kind {
            case .sequence(let items, _): items.isEmpty
            case .mapping(let pairs, _): pairs.isEmpty
            default: false
            }
        }
        var text: String? { if case let .scalar(text, _, _) = kind { text } else { nil } }
    }

    let source: String
    let scalars: [Unicode.Scalar]
    let root: Node
    let value: YAMLValue
    private let anchors: [String: Node]

    init(_ source: String) throws {
        self.source = source
        scalars = Array(source.unicodeScalars)
        var builder = try Builder(source: source, scalars: scalars)
        root = try builder.document()
        anchors = builder.anchors
        value = try Self.resolve(root, anchors, depth: 0)
    }

    // MARK: Values

    private static func resolve(_ node: Node, _ anchors: [String: Node], depth: Int) throws -> YAMLValue {
        guard depth < 100 else { throw YAMLDocumentError.unsupportedKey }
        switch node.kind {
        case let .scalar(text, plain, _): return scalar(text, plain: plain, tag: node.tag)
        case let .alias(name):
            guard let target = anchors[name] else { throw YAMLDocumentError.unsupportedKey }
            return try resolve(target, anchors, depth: depth + 1)
        case let .sequence(items, _): return .sequence(try items.map { try resolve($0, anchors, depth: depth + 1) })
        case let .mapping(pairs, _):
            var seen: Set<String> = []
            return .mapping(try pairs.map { pair in
                guard let key = pair.key.text else { throw YAMLDocumentError.unsupportedKey }
                guard seen.insert(key).inserted else { throw YAMLDocumentError.duplicateKey(key) }
                return .init(key, try resolve(pair.value, anchors, depth: depth + 1))
            })
        }
    }

    /// YAML 1.2 core schema, as read by the CLI and the previous editor.
    static func scalar(_ text: String, plain: Bool, tag: String? = nil) -> YAMLValue {
        if tag == "tag:yaml.org,2002:str" || tag == "!" { return .string(text) }
        guard plain else { return .string(text) }
        switch text {
        case "", "~", "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        default: break
        }
        if text.range(of: #"^[-+]?[0-9]+$"#, options: .regularExpression) != nil, let number = Int(text) { return .int(number) }
        if text.hasPrefix("0x"), let number = Int(text.dropFirst(2), radix: 16) { return .int(number) }
        if text.hasPrefix("0o"), let number = Int(text.dropFirst(2), radix: 8) { return .int(number) }
        if text.range(of: #"^[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?$"#, options: .regularExpression) != nil,
           let number = Double(text) { return .double(number) }
        return .string(text)
    }

    func node(at path: YAMLPath) -> Node? {
        path.reduce(root as Node?) { node, step in node.flatMap { child(of: $0, step) } }
    }

    private func child(of node: Node, _ step: YAMLStep) -> Node? {
        switch (node.kind, step) {
        case let (.mapping(pairs, _), .key(key)): pairs.first { $0.key.text == key }?.value
        case let (.sequence(items, _), .index(index)): items.indices.contains(index) ? items[index] : nil
        default: nil
        }
    }

    func value(at path: YAMLPath) -> YAMLValue? { value.value(at: path) }

    // MARK: Text geometry

    private func lineStart(_ offset: Int) -> Int {
        var index = offset
        while index > 0, scalars[index - 1] != "\n" { index -= 1 }
        return index
    }

    /// The first offset of the next line, or the end of the document.
    private func nextLine(_ offset: Int) -> Int {
        var index = offset
        while index < scalars.count, scalars[index] != "\n" { index += 1 }
        return min(index + 1, scalars.count)
    }

    private func column(_ offset: Int) -> Int {
        let start = lineStart(offset)
        return offset - start - (start == 0 && scalars.first == "\u{FEFF}" ? 1 : 0)
    }

    private func lineContent(_ start: Int) -> ArraySlice<Unicode.Scalar> {
        var end = nextLine(start)
        while end > start, scalars[end - 1] == "\n" || scalars[end - 1] == "\r" { end -= 1 }
        return scalars[start..<end]
    }

    private func text(_ range: Range<Int>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[range])
        return String(view)
    }

    private func replacing(_ edits: [(Range<Int>, String)]) -> String {
        var view = String.UnicodeScalarView()
        var cursor = 0
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            view.append(contentsOf: scalars[cursor..<range.lowerBound])
            view.append(contentsOf: replacement.unicodeScalars)
            cursor = range.upperBound
        }
        view.append(contentsOf: scalars[cursor...])
        return String(view)
    }

    private var newline: String { source.unicodeScalars.contains("\r") && source.contains("\r\n") ? "\r\n" : "\n" }

    /// Skips white space and comments between tokens.
    private func skipGap(_ offset: Int) -> Int {
        var index = offset
        while index < scalars.count {
            switch scalars[index] {
            case " ", "\t", "\r", "\n": index += 1
            case "#":
                while index < scalars.count, scalars[index] != "\n" { index += 1 }
            default: return index
            }
        }
        return index
    }

    private func colon(after key: Node) throws -> Int {
        let index = skipGap(key.end)
        guard index < scalars.count, scalars[index] == ":" else { throw unsafe("key") }
        return index + 1
    }

    /// Past `&anchor` and `!tag`.
    private func contentStart(_ node: Node) -> Int {
        guard node.anchor != nil || node.tag != nil else { return node.start }
        var index = node.start
        while index < node.end, scalars[index] == "&" || scalars[index] == "!" {
            while index < node.end, !" \t\r\n".unicodeScalars.contains(scalars[index]) { index += 1 }
            index = min(skipGap(index), node.end)
        }
        return index
    }

    /// Offset of the dash that introduces each block sequence item.
    private func dashes(_ node: Node, _ items: [Node]) throws -> [Int] {
        var cursor = contentStart(node)
        return try items.map { item in
            let dash = skipGap(cursor)
            guard dash < scalars.count, scalars[dash] == "-", dash <= item.start else { throw unsafe("sequence") }
            cursor = max(item.end, dash + 1)
            return dash
        }
    }

    private func unsafe(_ reason: String) -> YAMLDocumentError { .unsafeEdit(reason) }

    /// Number of spaces per nesting level, taken from the document itself.
    private var indentStep: Int {
        func find(_ node: Node) -> Int? {
            switch node.kind {
            case let .mapping(pairs, false):
                guard let first = pairs.first else { return nil }
                for pair in pairs {
                    if case let .mapping(inner, false) = pair.value.kind, let key = inner.first?.key,
                       column(key.start) > column(first.key.start) {
                        return column(key.start) - column(first.key.start)
                    }
                    if let step = find(pair.value) { return step }
                }
                return nil
            case let .sequence(items, false): return items.lazy.compactMap(find).first
            default: return nil
            }
        }
        return find(root) ?? 2
    }

    /// Whether list dashes are indented below their key. Both forms are common.
    private var indentsSequences: Bool {
        func find(_ node: Node) -> Bool? {
            switch node.kind {
            case let .mapping(pairs, false):
                for pair in pairs {
                    if case let .sequence(items, false) = pair.value.kind, !items.isEmpty {
                        return column(contentStart(pair.value)) > column(pair.key.start)
                    }
                    if let found = find(pair.value) { return found }
                }
                return nil
            case let .sequence(items, false): return items.lazy.compactMap(find).first
            default: return nil
            }
        }
        return find(root) ?? true
    }

    private var style: YAMLEmitter.Style {
        func find(_ node: Node) -> Bool {
            switch node.kind {
            case let .mapping(pairs, flow): !flow && pairs.contains { find($0.value) }
            case let .sequence(items, flow): flow ? !items.isEmpty : items.contains(where: find)
            default: false
            }
        }
        return .init(step: indentStep, indentsSequences: indentsSequences, inlineLists: find(root))
    }

    // MARK: Edits

    /// Every edit is checked: the new text must parse to exactly the requested
    /// value and keep every comment outside the removed range.
    func applying(_ edit: YAMLEdit) throws -> YAMLDocument {
        let expected = try value.applying(edit)
        if expected == value, !edit.isReorder { return self }
        let result = try write(edit)
        let document: YAMLDocument
        do { document = try YAMLDocument(result.text) }
        catch { throw unsafe("syntax") }
        guard document.value == expected else { throw unsafe("value") }
        try checkComments(document, removed: result.removed)
        return document
    }

    private func checkComments(_ next: YAMLDocument, removed: [Range<Int>]) throws {
        guard source.contains("#") else { return }
        var kept = next.comments(outside: []).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        for comment in comments(outside: removed) {
            guard let count = kept[comment], count > 0 else { throw unsafe("comment") }
            kept[comment] = count - 1
        }
    }

    /// Comment texts found between tokens. Hashes inside scalars are data.
    private func comments(outside ranges: [Range<Int>]) -> [String] {
        var leaves: [Range<Int>] = []
        func collect(_ node: Node) {
            switch node.kind {
            case let .scalar(_, _, block):
                // A literal's header line can carry a comment.
                leaves.append((block ? nextLine(contentStart(node)) : node.start)..<max(node.end, node.start))
            case .alias: leaves.append(node.start..<node.end)
            case let .sequence(items, _): items.forEach(collect)
            case let .mapping(pairs, _): pairs.forEach { collect($0.key); collect($0.value) }
            }
        }
        collect(root)
        leaves = leaves.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var comments: [String] = []
        var index = 0
        var leaf = 0
        while index < scalars.count {
            while leaf < leaves.count, leaves[leaf].upperBound <= index { leaf += 1 }
            if leaf < leaves.count, leaves[leaf].contains(index) { index = leaves[leaf].upperBound; continue }
            if scalars[index] == "#", index == 0 || " \t\n\r".unicodeScalars.contains(scalars[index - 1]) {
                let start = index
                while index < scalars.count, scalars[index] != "\n", scalars[index] != "\r" { index += 1 }
                if !ranges.contains(where: { $0.contains(start) }) { comments.append(text(start..<index)) }
            } else { index += 1 }
        }
        return comments
    }

    private struct Output {
        var text: String
        var removed: [Range<Int>] = []
    }

    private func write(_ edit: YAMLEdit) throws -> Output {
        switch edit {
        case let .set(path, value):
            guard !path.isEmpty else { throw unsafe("root") }
            // An alias is replaced by a private copy, so other users keep their value.
            for count in 1..<max(path.count, 1) {
                let prefix = Array(path.prefix(count))
                guard let node = node(at: prefix) else { break }
                if case .alias = node.kind {
                    let copy = try self.value(at: prefix)!.applying(.set(Array(path.dropFirst(count)), value))
                    return try set(prefix, to: copy)
                }
            }
            return try set(path, to: value)
        case let .remove(path): return try removeEntry(path)
        case let .rename(path, newKey): return try rename(path, to: newKey)
        case let .insert(path, index, value): return try insert(path, index, value)
        case let .reorder(path, order): return try reorder(path, order)
        }
    }

    private func set(_ path: YAMLPath, to value: YAMLValue) throws -> Output {
        guard let parent = node(at: path.dropLast()) else { throw unsafe("path") }
        guard let node = node(at: path) else {
            guard case let .key(key) = path.last else { throw unsafe("path") }
            return try add(key, value, to: parent, path: path.dropLast())
        }
        return try replace(node, parent: parent, with: value)
    }

    private func replace(_ node: Node, parent: Node, with value: YAMLValue) throws -> Output {
        if case let .scalar(_, plain, block) = node.kind, !value.isCollection {
            let range = contentStart(node)..<node.end
            if block { throw unsafe("block scalar") }
            let quoted = !plain && range.lowerBound < range.upperBound ? scalars[range.lowerBound] : nil
            var text = try YAMLEmitter.scalar(value, quote: quoted, flow: parent.isFlow)
            if range.isEmpty { text = " " + text }
            return Output(text: replacing([(range, text)]))
        }
        if parent.isFlow || node.isFlow && !node.isEmptyCollection {
            return Output(text: replacing([(contentStart(node)..<node.end, try YAMLEmitter.flow(value))]))
        }
        // Rewrite one block value in place: everything after "key:" or "-".
        guard node.anchor == nil, node.tag == nil else { throw unsafe("anchor") }
        switch parent.kind {
        case let .mapping(pairs, _):
            guard let pair = pairs.first(where: { $0.value === node }) else { throw unsafe("path") }
            return try replaceBlock(node, after: try colon(after: pair.key), indent: column(pair.key.start),
                                    with: value, sequenceOffset: indentsSequences ? indentStep : 0)
        case let .sequence(items, _):
            let dash = try dashes(parent, items)[items.firstIndex { $0 === node }!]
            return try replaceBlock(node, after: dash + 1, indent: column(dash), with: value, sequenceOffset: indentStep)
        default: throw unsafe("path")
        }
    }

    private func replaceBlock(_ node: Node, after start: Int, indent: Int, with value: YAMLValue,
                              sequenceOffset: Int) throws -> Output {
        let rendered: String
        if value.isCollection, !value.isEmptyCollection, !(style.inlineLists && value.isScalarList) {
            let offset = value.items == nil ? indentStep : sequenceOffset
            rendered = try YAMLEmitter.block(value, indent: indent + offset, style: style).joined(separator: newline)
        } else {
            let text = value.isCollection ? try YAMLEmitter.flow(value) : try YAMLEmitter.scalar(value, quote: nil, flow: false)
            // An inline value keeps the comment that follows the key.
            if node.start == node.end || lineStart(node.start) == lineStart(start) {
                return Output(text: replacing([(start..<max(node.end, start), " " + text)]))
            }
            let contentLine = lineStart(node.start)
            return Output(text: replacing([(start..<start, " " + text), (contentLine..<nextLine(node.end), "")]))
        }
        // Keep "key:  # comment" and move the rendered block to the following lines.
        if node.isCollection, !node.isFlow, !node.isEmptyCollection {
            let contentLine = lineStart(node.start)
            let end = trimmedLineEnd(node.end)
            return Output(text: replacing([(contentLine..<end, rendered)]))
        }
        let lineEnd = trimmedLineEnd(max(node.end, start))
        let trailing = text(max(node.end, start)..<lineEnd)
        let keep = trailing.trimmingCharacters(in: .whitespaces)
        guard keep.isEmpty || keep.hasPrefix("#"), !text(start..<max(node.end, start)).contains("#") else { throw unsafe("comment") }
        return Output(text: replacing([(start..<lineEnd, (keep.isEmpty ? "" : " " + keep) + newline + rendered)]))
    }

    /// End of the line without its line break.
    private func trimmedLineEnd(_ offset: Int) -> Int {
        var index = offset
        while index < scalars.count, scalars[index] != "\n" { index += 1 }
        while index > offset, scalars[index - 1] == "\r" { index -= 1 }
        return index
    }

    /// The start of the line that follows a block entry including its indented trailing comments.
    private func endOfEntry(_ node: Node, column limit: Int) -> Int {
        var end = nextLine(node.end)
        var cursor = end
        while cursor < scalars.count {
            let line = lineContent(cursor)
            let spaces = line.prefix { $0 == " " }.count
            if spaces == line.count { cursor = nextLine(cursor); continue }
            guard line[line.startIndex + spaces] == "#", spaces > limit else { break }
            cursor = nextLine(cursor)
            end = cursor
        }
        return end
    }

    private func add(_ key: String, _ value: YAMLValue, to parent: Node, path: YAMLPath) throws -> Output {
        let name = try YAMLEmitter.scalar(.string(key), quote: nil, flow: parent.isFlow)
        switch parent.kind {
        case let .mapping(pairs, flow) where !pairs.isEmpty:
            let last = pairs.last!
            if flow {
                let addition = ", " + name + ": " + (try YAMLEmitter.flow(value))
                return Output(text: replacing([(last.value.end..<last.value.end, addition)]))
            }
            let indent = column(pairs[0].key.start)
            let lines = try YAMLEmitter.entry(name, value, indent: indent, style: style)
            return insertLines(lines, at: endOfEntry(last.value, column: indent))
        case .mapping, .scalar:
            guard !path.isEmpty, self.value(at: path) == .null || parent.isEmptyCollection else { throw unsafe("path") }
            return try set(path, to: .mapping([.init(key, value)]))
        default: throw unsafe("path")
        }
    }

    private func insertLines(_ lines: [String], at offset: Int) -> Output {
        let block = lines.joined(separator: newline)
        let atEnd = offset == scalars.count && scalars.last != "\n"
        return Output(text: replacing([(offset..<offset, atEnd ? newline + block : block + newline)]))
    }

    private func insert(_ path: YAMLPath, _ index: Int, _ value: YAMLValue) throws -> Output {
        guard let node = node(at: path) else {
            guard case .key = path.last else { throw unsafe("path") }
            return try set(path, to: .sequence([value]))
        }
        guard case let .sequence(items, flow) = node.kind else {
            if case .alias = node.kind { return try write(.set(path, try self.value(at: path)!.applying(.insert([], index: index, value)))) }
            return try set(path, to: .sequence([value]))
        }
        guard !items.isEmpty else { return try set(path, to: .sequence([value])) }
        if flow {
            let text = try YAMLEmitter.flow(value)
            if index < items.count { return Output(text: replacing([(items[index].start..<items[index].start, text + ", ")])) }
            return Output(text: replacing([(items.last!.end..<items.last!.end, ", " + text)]))
        }
        let marks = try dashes(node, items)
        let indent = column(marks[0])
        guard lineStart(marks[0]) + indent == marks[0], scalars[lineStart(marks[0])..<marks[0]].allSatisfy({ $0 == " " }) else {
            throw unsafe("nested sequence")
        }
        let lines = try YAMLEmitter.item(value, indent: indent, style: style)
        let offset = index < items.count ? lineStart(marks[index]) : endOfEntry(items.last!, column: indent)
        return insertLines(lines, at: offset)
    }

    private func rename(_ path: YAMLPath, to newKey: String) throws -> Output {
        guard case let .key(old) = path.last, let parent = node(at: path.dropLast()),
              case let .mapping(pairs, flow) = parent.kind, let pair = pairs.first(where: { $0.key.text == old }),
              case let .scalar(_, plain, block) = pair.key.kind, !block else { throw unsafe("path") }
        let start = contentStart(pair.key)
        let text = try YAMLEmitter.scalar(.string(newKey), quote: plain ? nil : scalars[start], flow: flow)
        return Output(text: replacing([(start..<pair.key.end, text)]))
    }

    private func removeEntry(_ path: YAMLPath) throws -> Output {
        guard let parent = node(at: path.dropLast()) else { throw unsafe("path") }
        switch (parent.kind, path.last) {
        case let (.mapping(pairs, flow), .key(key)):
            guard let index = pairs.firstIndex(where: { $0.key.text == key }) else { throw unsafe("path") }
            let ranges = pairs.map { $0.key.start..<max($0.value.end, $0.key.end) }
            if flow { return try removeFlow(index, ranges, parent) }
            return try removeBlock(index, starts: ranges.map(\.lowerBound), last: pairs[index].value, parent: parent,
                                   path: path.dropLast(), empty: "{}")
        case let (.sequence(items, flow), .index(index)):
            guard items.indices.contains(index) else { throw unsafe("path") }
            if flow { return try removeFlow(index, items.map { $0.start..<$0.end }, parent) }
            return try removeBlock(index, starts: try dashes(parent, items), last: items[index], parent: parent,
                                   path: path.dropLast(), empty: "[]")
        default: throw unsafe("path")
        }
    }

    private func removeFlow(_ index: Int, _ entries: [Range<Int>], _ parent: Node) throws -> Output {
        let range: Range<Int>
        if index + 1 < entries.count { range = entries[index].lowerBound..<entries[index + 1].lowerBound }
        else if index > 0 { range = entries[index - 1].upperBound..<entries[index].upperBound }
        else { range = (contentStart(parent) + 1)..<(parent.end - 1) }
        return Output(text: replacing([(range, "")]), removed: [entries[index]])
    }

    private func removeBlock(_ index: Int, starts: [Int], last: Node, parent: Node, path: YAMLPath,
                             empty: String) throws -> Output {
        let start = starts[index]
        let indent = column(start)
        let line = lineStart(start)
        guard scalars[line..<start].allSatisfy({ $0 == " " }) else {
            // "- name: x" keeps its dash when a later field becomes the first one.
            guard index == 0, starts.count > 1, !text(last.end..<starts[1]).contains("#") else { throw unsafe("inline entry") }
            return Output(text: replacing([(start..<starts[1], "")]), removed: [start..<last.end])
        }
        var from = line
        // Comments directly above an entry describe it. The first entry's may be a section heading.
        if index > 0 {
            while from > 0 {
                let previous = lineStart(from - 1)
                let content = lineContent(previous)
                guard content.prefix(while: { $0 == " " }).count == indent, content.dropFirst(indent).first == "#" else { break }
                from = previous
            }
        }
        var to = endOfEntry(last, column: indent)
        // Do not leave two blank lines where the entry stood between blank lines.
        if from > 0, lineContent(lineStart(from - 1)).allSatisfy({ $0 == " " }) {
            while to < scalars.count, lineContent(to).allSatisfy({ $0 == " " }) { to = nextLine(to) }
        }
        var edits: [(Range<Int>, String)] = [(from..<to, "")]
        if starts.count == 1 {
            let anchor = try emptyMark(of: parent, path: path)
            edits.append((anchor..<anchor, " " + empty))
        }
        return Output(text: replacing(edits), removed: [from..<to])
    }

    /// Where "{}" or "[]" belongs after the last block entry was removed.
    private func emptyMark(of node: Node, path: YAMLPath) throws -> Int {
        guard node.anchor == nil, node.tag == nil, let parent = self.node(at: path.dropLast()) else { throw unsafe("anchor") }
        switch parent.kind {
        case let .mapping(pairs, _):
            guard let pair = pairs.first(where: { $0.value === node }) else { throw unsafe("path") }
            return try colon(after: pair.key)
        default: throw unsafe("path")
        }
    }

    private func reorder(_ path: YAMLPath, _ order: [Int]) throws -> Output {
        guard let node = node(at: path), case let .sequence(items, flow) = node.kind else { throw unsafe("path") }
        if flow {
            return Output(text: replacing(zip(items, order).map { ($0.start..<$0.end, text(items[$1].start..<items[$1].end)) }))
        }
        let marks = try dashes(node, items)
        guard marks.allSatisfy({ mark in scalars[lineStart(mark)..<mark].allSatisfy { $0 == " " } }) else { throw unsafe("nested sequence") }
        let first = lineStart(marks[0])
        let end = endOfEntry(items.last!, column: column(marks[0]))
        // Each item takes the comments directly above it along.
        var starts = [first]
        for mark in marks.dropFirst() {
            var from = lineStart(mark)
            while from > starts.last!, lineContent(lineStart(from - 1)).first(where: { $0 != " " }) == "#",
                  lineStart(from - 1) >= nextLine(items[starts.count - 1].end) { from = lineStart(from - 1) }
            starts.append(from)
        }
        let chunks = starts.indices.map { index -> String in
            var chunk = text(starts[index]..<(index + 1 < starts.count ? starts[index + 1] : end))
            if !chunk.hasSuffix("\n"), !chunk.hasSuffix("\r\n") { chunk += newline }
            return chunk
        }
        var reordered = order.map { chunks[$0] }.joined()
        if end == scalars.count, scalars.last != "\n" { reordered.removeLast() }
        return Output(text: replacing([(first..<end, reordered)]))
    }
}

// MARK: - Parsing

private struct Builder {
    private let scalars: [Unicode.Scalar]
    private var events: [Event] = []
    private var cursor = 0
    var anchors: [String: YAMLDocument.Node] = [:]

    private struct Event {
        enum Kind { case scalar(String, plain: Bool, block: Bool), sequence(Bool), mapping(Bool), alias(String), end }
        let kind: Kind
        let anchor, tag: String?
        let start, end: Int
    }

    init(source: String, scalars: [Unicode.Scalar]) throws {
        self.scalars = scalars
        // A byte order mark would shift the first line's columns.
        let mark = scalars.first == "\u{FEFF}" ? 1 : 0
        let data = Data(source.utf8.dropFirst(mark * 3))
        try data.withUnsafeBytes { bytes in
            var parser = yaml_parser_t()
            guard yaml_parser_initialize(&parser) != 0 else { throw YAMLDocumentError.syntax(line: 0) }
            defer { yaml_parser_delete(&parser) }
            yaml_parser_set_encoding(&parser, YAML_UTF8_ENCODING)
            yaml_parser_set_input_string(&parser, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            var documents = 0
            while true {
                var event = yaml_event_t()
                guard yaml_parser_parse(&parser, &event) != 0 else {
                    throw YAMLDocumentError.syntax(line: Int(parser.problem_mark.line) + 1)
                }
                defer { yaml_event_delete(&event) }
                let start = min(Int(event.start_mark.index) + mark, scalars.count)
                let end = min(Int(event.end_mark.index) + mark, scalars.count)
                func string(_ pointer: UnsafeMutablePointer<UInt8>?) -> String? {
                    pointer.map { String(cString: $0) }
                }
                switch event.type {
                case YAML_STREAM_END_EVENT: return
                case YAML_DOCUMENT_START_EVENT:
                    documents += 1
                    guard documents == 1 else { throw YAMLDocumentError.multipleDocuments }
                case YAML_ALIAS_EVENT:
                    events.append(Event(kind: .alias(string(event.data.alias.anchor) ?? ""), anchor: nil, tag: nil, start: start, end: end))
                case YAML_SCALAR_EVENT:
                    let scalar = event.data.scalar
                    let text = String(decoding: UnsafeBufferPointer(start: scalar.value, count: scalar.length), as: UTF8.self)
                    let block = scalar.style == YAML_LITERAL_SCALAR_STYLE || scalar.style == YAML_FOLDED_SCALAR_STYLE
                    events.append(Event(kind: .scalar(text, plain: scalar.style == YAML_PLAIN_SCALAR_STYLE, block: block),
                                        anchor: string(scalar.anchor), tag: string(scalar.tag), start: start, end: end))
                case YAML_SEQUENCE_START_EVENT:
                    let data = event.data.sequence_start
                    events.append(Event(kind: .sequence(data.style == YAML_FLOW_SEQUENCE_STYLE), anchor: string(data.anchor),
                                        tag: string(data.tag), start: start, end: end))
                case YAML_MAPPING_START_EVENT:
                    let data = event.data.mapping_start
                    events.append(Event(kind: .mapping(data.style == YAML_FLOW_MAPPING_STYLE), anchor: string(data.anchor),
                                        tag: string(data.tag), start: start, end: end))
                case YAML_SEQUENCE_END_EVENT, YAML_MAPPING_END_EVENT:
                    events.append(Event(kind: .end, anchor: nil, tag: nil, start: start, end: end))
                default: break
                }
            }
        }
    }

    mutating func document() throws -> YAMLDocument.Node {
        guard !events.isEmpty else { throw YAMLDocumentError.syntax(line: 1) }
        return try node(depth: 0)
    }

    private mutating func node(depth: Int) throws -> YAMLDocument.Node {
        guard depth < 100 else { throw YAMLDocumentError.unsupportedKey }
        let event = events[cursor]
        cursor += 1
        let result: YAMLDocument.Node
        func make(_ kind: YAMLDocument.Node.Kind, end: Int) -> YAMLDocument.Node {
            YAMLDocument.Node(kind, anchor: event.anchor, tag: event.tag, start: event.start, end: end)
        }
        switch event.kind {
        case let .scalar(text, plain, block):
            var end = event.end
            // libyaml ends literals after their trailing line breaks.
            if block { while end > event.start, " \t\r\n".unicodeScalars.contains(scalars[end - 1]) { end -= 1 } }
            result = make(.scalar(text, plain: plain, block: block), end: end)
        case let .alias(name):
            guard anchors[name] != nil else { throw YAMLDocumentError.unsupportedKey }
            return make(.alias(name), end: event.end)
        case let .sequence(flow):
            var items: [YAMLDocument.Node] = []
            while !atEnd { items.append(try node(depth: depth + 1)) }
            result = make(.sequence(items, flow: flow), end: flow ? events[cursor].end : items.last?.end ?? event.end)
            cursor += 1
        case let .mapping(flow):
            var pairs: [(key: YAMLDocument.Node, value: YAMLDocument.Node)] = []
            while !atEnd {
                let key = try node(depth: depth + 1)
                guard key.text != nil else { throw YAMLDocumentError.unsupportedKey }
                pairs.append((key, try node(depth: depth + 1)))
            }
            let last = pairs.last.map { max($0.value.end, $0.key.end) } ?? event.end
            result = make(.mapping(pairs, flow: flow), end: flow ? events[cursor].end : last)
            cursor += 1
        case .end: throw YAMLDocumentError.unsupportedKey
        }
        if let anchor = event.anchor { anchors[anchor] = result }
        return result
    }

    private var atEnd: Bool { if case .end = events[cursor].kind { true } else { false } }
}
