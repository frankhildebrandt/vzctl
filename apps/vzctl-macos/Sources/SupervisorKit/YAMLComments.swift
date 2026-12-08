internal import CYaml
import Foundation

enum YAMLComments {
    /// Reformatting a flow map or deleting an annotated field can detach comments.
    /// Keep those as standalone comments. A hash within a scalar is part of the node's value.
    static func retainingComments(from source: String, in rendered: String) throws -> String {
        guard source.contains("#") else { return rendered }
        var kept = try yamlComments(rendered).reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let detached = try yamlComments(source).filter { comment in
            guard let count = kept[comment], count > 0 else { return true }
            kept[comment] = count - 1
            return false
        }
        return detached.isEmpty ? rendered : detached.joined(separator: "\n") + "\n" + rendered
    }

    /// libyaml's scanner excludes comments from tokens, except on block scalar headers.
    private static func yamlComments(_ yaml: String) throws -> [String] {
        let scalars = Array(yaml.unicodeScalars)
        var comments: [String] = []
        func collect(_ gap: ArraySlice<Unicode.Scalar>) {
            for line in gap.split(whereSeparator: CharacterSet.newlines.contains) {
                if let hash = line.firstIndex(of: "#") { comments.append(String(String.UnicodeScalarView(line[hash...]))) }
            }
        }
        return try Data(yaml.utf8).withUnsafeBytes { bytes in
            var parser = yaml_parser_t()
            guard yaml_parser_initialize(&parser) != 0 else { throw SettingsError.invalidDocument }
            defer { yaml_parser_delete(&parser) }
            yaml_parser_set_encoding(&parser, YAML_UTF8_ENCODING)
            yaml_parser_set_input_string(&parser, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            var cursor = 0
            while true {
                var token = yaml_token_t()
                guard yaml_parser_scan(&parser, &token) != 0 else { throw SettingsError.invalidDocument }
                defer { yaml_token_delete(&token) }
                let start = min(token.start_mark.index, scalars.count)
                let end = min(token.end_mark.index, scalars.count)
                if cursor < start { collect(scalars[cursor..<start]) }
                if token.type == YAML_SCALAR_TOKEN,
                   token.data.scalar.style == YAML_LITERAL_SCALAR_STYLE || token.data.scalar.style == YAML_FOLDED_SCALAR_STYLE {
                    collect(scalars[start..<end].prefix(while: { !CharacterSet.newlines.contains($0) }))
                }
                cursor = max(cursor, end)
                if token.type == YAML_STREAM_END_TOKEN { return comments }
            }
        }
    }
}
