import Foundation

/// A value read from the YAML subset Codec's own files use: block maps and lists nested by
/// indentation, `[a, b]` lists on one line, plain, single- and double-quoted scalars, and `#` comments.
/// Anchors, tags, `{…}` maps and multi-line scalars aren't part of it.
public indirect enum YAMLValue: Equatable, Sendable {
    case scalar(String)
    case list([YAMLValue])
    /// Keys in the order the file has them.
    case map([YAMLEntry])

    public var string: String? {
        if case .scalar(let value) = self { return value }
        return nil
    }

    public var list: [YAMLValue]? {
        if case .list(let values) = self { return values }
        return nil
    }

    public var entries: [YAMLEntry]? {
        if case .map(let entries) = self { return entries }
        return nil
    }

    /// The value under `key` in a map; the last one when a key is there twice.
    public subscript(key: String) -> YAMLValue? {
        entries?.last { $0.key == key }?.value
    }

    /// A scalar as a list of one, a list's scalars; nil for anything else.
    public var strings: [String]? {
        switch self {
        case .scalar(let value): value.isEmpty ? [] : [value]
        case .list(let values): values.allSatisfy { $0.string != nil } ? values.compactMap(\.string) : nil
        case .map: nil
        }
    }
}

public struct YAMLEntry: Equatable, Sendable {
    public var key: String
    public var value: YAMLValue

    public init(_ key: String, _ value: YAMLValue) {
        self.key = key
        self.value = value
    }
}

public enum YAML {
    /// What's wrong with a file, and on which line (counted from 1).
    public struct Failure: Error, Equatable, LocalizedError, Sendable {
        public var line: Int
        public var message: String

        public init(line: Int, message: String) {
            self.line = line
            self.message = message
        }

        public var errorDescription: String? { "Line \(line): \(message)" }
    }

    /// The document's value: an empty map for a file with nothing in it.
    public static func parse(_ text: String) throws -> YAMLValue {
        var parser = Parser(lines: try lines(of: text))
        guard !parser.lines.isEmpty else { return .map([]) }
        let value = try parser.block(indent: parser.lines[0].indent)
        if parser.index < parser.lines.count {
            let line = parser.lines[parser.index]
            throw Failure(line: line.number, message: "This line is indented less than the first one, or more than what it’s under.")
        }
        return value
    }

    struct Line {
        var number: Int
        var indent: Int
        var text: String
    }

    /// The lines with something on them, without comments; tabs can't indent.
    static func lines(of text: String) throws -> [Line] {
        var result: [Line] = []
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        for (offset, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let raw = String(raw)
            if raw == "---" || raw == "..." { continue }
            let indent = raw.prefix { $0 == " " }.count
            let rest = raw.dropFirst(indent)
            if rest.first == "\t" {
                throw Failure(line: offset + 1, message: "Indent with spaces, not tabs.")
            }
            let content = withoutComment(String(rest)).trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty else { continue }
            result.append(Line(number: offset + 1, indent: indent, text: content))
        }
        return result
    }

    /// The text before a `#` that starts a comment: at the start, or after a space, and not in quotes.
    static func withoutComment(_ text: String) -> String {
        var quote: Character?
        var previous: Character = " "
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                if character == open { quote = nil }
                if character == "\\", open == "\"" {
                    index = text.index(after: index)
                    if index == text.endIndex { break }
                }
            } else if character == "\"" || character == "'", previous == " " || previous == "[" || previous == "," || previous == ":" {
                quote = character
            } else if character == "#", previous == " " || previous == "\t" {
                return String(text[..<index])
            }
            previous = character
            index = text.index(after: index)
        }
        return text
    }

    struct Parser {
        var lines: [Line]
        var index = 0

        /// What starts at the current line, at `indent`: a list, a map or a scalar.
        mutating func block(indent: Int) throws -> YAMLValue {
            let line = lines[index]
            if isListItem(line.text) { return try list(indent: indent) }
            if YAML.pair(line.text) != nil { return try map(indent: indent) }
            index += 1
            return try YAML.scalarOrFlow(line.text, line: line.number)
        }

        mutating func list(indent: Int) throws -> YAMLValue {
            var items: [YAMLValue] = []
            while index < lines.count, lines[index].indent == indent, isListItem(lines[index].text) {
                let line = lines[index]
                let item = String(line.text.dropFirst()).trimmingCharacters(in: .whitespaces)
                if item.isEmpty {
                    // `-` alone: the item is what's indented under it.
                    index += 1
                    guard index < lines.count, lines[index].indent > indent else { items.append(.scalar("")); continue }
                    items.append(try block(indent: lines[index].indent))
                } else if YAML.pair(item) != nil || isListItem(item) {
                    // `- key: value`: a map (or a list) whose first line starts after the dash, the rest
                    // lined up with it.
                    let column = indent + (line.text.count - item.count)
                    lines[index] = Line(number: line.number, indent: column, text: item)
                    items.append(try block(indent: column))
                } else {
                    index += 1
                    items.append(try YAML.scalarOrFlow(item, line: line.number))
                }
            }
            return .list(items)
        }

        mutating func map(indent: Int) throws -> YAMLValue {
            var entries: [YAMLEntry] = []
            while index < lines.count, lines[index].indent == indent, !isListItem(lines[index].text) {
                let line = lines[index]
                guard let (key, rest) = YAML.pair(line.text) else {
                    throw Failure(line: line.number, message: "Expected “name: value”.")
                }
                index += 1
                if !rest.isEmpty {
                    entries.append(YAMLEntry(key, try YAML.scalarOrFlow(rest, line: line.number)))
                } else if index < lines.count, lines[index].indent > indent {
                    entries.append(YAMLEntry(key, try block(indent: lines[index].indent)))
                } else if index < lines.count, lines[index].indent == indent, isListItem(lines[index].text) {
                    // A list may sit at its key's indent.
                    entries.append(YAMLEntry(key, try list(indent: indent)))
                } else {
                    entries.append(YAMLEntry(key, .scalar("")))
                }
            }
            if index < lines.count, lines[index].indent > indent {
                throw Failure(line: lines[index].number, message: "This line is indented more than the one before it.")
            }
            return .map(entries)
        }

        private func isListItem(_ text: String) -> Bool {
            text == "-" || text.hasPrefix("- ")
        }
    }

    /// `key: value`, splitting at the first `: ` (or a final `:`) outside quotes; the key may be quoted.
    static func pair(_ text: String) -> (String, String)? {
        var key: String
        var rest: Substring
        if let quote = text.first, quote == "\"" || quote == "'" {
            guard let close = text.dropFirst().firstIndex(of: quote) else { return nil }
            key = String(text[text.index(after: text.startIndex)..<close])
            rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            rest = rest.dropFirst()
        } else {
            guard !text.hasPrefix("["), let colon = keyColon(in: text) else { return nil }
            key = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { return nil }
            rest = text[text.index(after: colon)...]
        }
        guard rest.isEmpty || rest.first == " " else { return nil }
        return (key, rest.trimmingCharacters(in: .whitespaces))
    }

    /// The colon that ends a plain key: the first followed by a space or the end of the line, outside
    /// quotes that start a word, so `echo "a: b"` stays one scalar.
    private static func keyColon(in text: String) -> String.Index? {
        var quote: Character?
        var previous: Character = " "
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if let open = quote {
                if character == open { quote = nil }
            } else if (character == "\"" || character == "'") && previous == " " {
                quote = character
            } else if character == ":", next == text.endIndex || text[next] == " " {
                return index
            }
            previous = character
            index = next
        }
        return nil
    }

    static func scalarOrFlow(_ text: String, line: Int) throws -> YAMLValue {
        if text.hasPrefix("[") {
            guard text.hasSuffix("]") else { throw Failure(line: line, message: "A list on one line ends with “]”.") }
            return .list(FrontMatter.list(text).map(YAMLValue.scalar))
        }
        if text == "{}" { return .map([]) }
        if text.hasPrefix("{") { throw Failure(line: line, message: "Write a map as “name: value” lines, not in braces.") }
        if text == "|" || text == ">" || text.hasPrefix("| ") || text.hasPrefix("> ") {
            throw Failure(line: line, message: "Values over several lines aren’t supported: keep it on one line.")
        }
        // `~` and `null` are nothing, as YAML has it.
        if text == "~" || text == "null" { return .scalar("") }
        return .scalar(FrontMatter.scalar(text))
    }
}
