import Foundation

/// A small TOML reader covering what the config needs: comments, `[table]` and
/// `[[array-of-tables]]` (one level deep), bare or quoted keys, basic and literal
/// strings (including the triple-quoted forms), integers, floats, booleans and
/// arrays. Tables come back as `[String: Any]`, arrays of tables as `[[String: Any]]`.
enum TOML {
    struct ParseError: Error, CustomStringConvertible {
        let line: Int
        let message: String
        var description: String { "line \(line): \(message)" }
    }

    static func parse(_ text: String) throws -> [String: Any] {
        var parser = Parser(Array(text.unicodeScalars))
        return try parser.parse()
    }
}

private struct Parser {
    private let chars: [Unicode.Scalar]
    private var index = 0
    private var line = 1
    private var root: [String: Any] = [:]
    private var table: (name: String, isArray: Bool)?

    init(_ chars: [Unicode.Scalar]) { self.chars = chars }

    private var peek: Unicode.Scalar? { index < chars.count ? chars[index] : nil }

    private func peek(_ offset: Int) -> Unicode.Scalar? {
        index + offset < chars.count ? chars[index + offset] : nil
    }

    private mutating func advance() -> Unicode.Scalar? {
        guard let c = peek else { return nil }
        index += 1
        if c == "\n" { line += 1 }
        return c
    }

    private func error(_ message: String) -> TOML.ParseError { TOML.ParseError(line: line, message: message) }

    private mutating func skipSpace(newlines: Bool) {
        while let c = peek {
            if c == " " || c == "\t" || c == "\r" || (newlines && c == "\n") {
                _ = advance()
            } else if c == "#" {
                while let c = peek, c != "\n" { _ = advance() }
            } else {
                break
            }
        }
    }

    mutating func parse() throws -> [String: Any] {
        while true {
            skipSpace(newlines: true)
            guard let c = peek else { break }
            if c == "[" {
                try parseHeader()
            } else {
                try parseKeyValue()
            }
            skipSpace(newlines: false)
            if let c = peek, c != "\n" { throw error("unexpected '\(c)' after value") }
        }
        return root
    }

    private mutating func parseHeader() throws {
        _ = advance()
        let isArray = peek == "["
        if isArray { _ = advance() }
        skipSpace(newlines: false)
        let name = try parseKey()
        skipSpace(newlines: false)
        guard advance() == "]", !isArray || advance() == "]" else { throw error("expected ']'") }

        if isArray {
            guard root[name] == nil || root[name] is [[String: Any]] else { throw error("'\(name)' is not an array of tables") }
            root[name] = (root[name] as? [[String: Any]] ?? []) + [[:]]
        } else {
            guard root[name] == nil else { throw error("table '\(name)' defined twice") }
            root[name] = [String: Any]()
        }
        table = (name, isArray)
    }

    private mutating func parseKeyValue() throws {
        let key = try parseKey()
        skipSpace(newlines: false)
        guard advance() == "=" else { throw error("expected '=' after key '\(key)'") }
        skipSpace(newlines: false)
        let value = try parseValue()

        guard let table else {
            guard root[key] == nil else { throw error("duplicate key '\(key)'") }
            root[key] = value
            return
        }
        if table.isArray {
            var array = root[table.name] as! [[String: Any]]
            guard array[array.count - 1][key] == nil else { throw error("duplicate key '\(key)'") }
            array[array.count - 1][key] = value
            root[table.name] = array
        } else {
            var dict = root[table.name] as! [String: Any]
            guard dict[key] == nil else { throw error("duplicate key '\(key)'") }
            dict[key] = value
            root[table.name] = dict
        }
    }

    private mutating func parseKey() throws -> String {
        if peek == "\"" || peek == "'" { return try parseString() }
        var key = ""
        while let c = peek, CharacterSet.alphanumerics.contains(c) || c == "_" || c == "-" {
            key.unicodeScalars.append(c)
            _ = advance()
        }
        guard !key.isEmpty else { throw error("expected a key") }
        return key
    }

    private mutating func parseValue() throws -> Any {
        guard let c = peek else { throw error("expected a value") }
        switch c {
        case "\"", "'": return try parseString()
        case "[": return try parseArray()
        case "t", "f": return try parseBool()
        default: return try parseNumber()
        }
    }

    private mutating func parseBool() throws -> Bool {
        for (word, value) in [("true", true), ("false", false)] {
            let scalars = Array(word.unicodeScalars)
            if (0..<scalars.count).allSatisfy({ peek($0) == scalars[$0] }) {
                index += scalars.count
                return value
            }
        }
        throw error("expected a value")
    }

    private mutating func parseNumber() throws -> Any {
        var text = ""
        while let c = peek, "0123456789+-._eE".unicodeScalars.contains(c) {
            if c != "_" { text.unicodeScalars.append(c) }
            _ = advance()
        }
        if let int = Int(text) { return int }
        if let double = Double(text) { return double }
        throw error(text.isEmpty ? "expected a value" : "invalid number '\(text)'")
    }

    private mutating func parseArray() throws -> [Any] {
        _ = advance()
        var values: [Any] = []
        while true {
            skipSpace(newlines: true)
            if peek == "]" { _ = advance(); return values }
            values.append(try parseValue())
            skipSpace(newlines: true)
            switch advance() {
            case ",": continue
            case "]": return values
            default: throw error("expected ',' or ']' in array")
            }
        }
    }

    private mutating func parseString() throws -> String {
        let quote = advance()!
        let literal = quote == "'"
        let multiline = peek == quote && peek(1) == quote
        if multiline {
            index += 2
            if peek == "\n" { _ = advance() }
        }
        var result = ""
        while true {
            guard let c = advance() else { throw error("unterminated string") }
            if c == quote {
                if !multiline { return result }
                if peek == quote && peek(1) == quote {
                    index += 2
                    return result
                }
                result.unicodeScalars.append(c)
            } else if c == "\n" && !multiline {
                throw error("newline in string")
            } else if c == "\\" && !literal {
                result.unicodeScalars.append(try parseEscape())
            } else {
                result.unicodeScalars.append(c)
            }
        }
    }

    private mutating func parseEscape() throws -> Unicode.Scalar {
        guard let c = advance() else { throw error("unterminated string") }
        switch c {
        case "n": return "\n"
        case "t": return "\t"
        case "r": return "\r"
        case "\"": return "\""
        case "\\": return "\\"
        case "u", "U":
            let count = c == "u" ? 4 : 8
            var hex = ""
            for _ in 0..<count { if let h = advance() { hex.unicodeScalars.append(h) } }
            guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else {
                throw error("invalid unicode escape")
            }
            return scalar
        default:
            throw error("invalid escape '\\\(c)'")
        }
    }
}
