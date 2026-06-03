//
//  HookConfigParser.swift
//  PingIsland
//
//  JSON and TOML hook configuration parsing.
//

import Foundation

enum HookConfigParser {
    static func parseJSONObject(from data: Data) -> [String: Any]? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return json
        }

        guard let string = String(data: data, encoding: .utf8) else {
            return nil
        }

        let sanitized = removeTrailingCommas(from: stripJSONComments(from: string))
        guard let sanitizedData = sanitized.data(using: .utf8) else {
            return nil
        }

        return try? JSONSerialization.jsonObject(with: sanitizedData) as? [String: Any]
    }

    private static func stripJSONComments(from string: String) -> String {
        var output = ""
        var index = string.startIndex
        var isInsideString = false
        var isEscaping = false
        var isLineComment = false
        var isBlockComment = false

        while index < string.endIndex {
            let character = string[index]
            let nextIndex = string.index(after: index)
            let nextCharacter = nextIndex < string.endIndex ? string[nextIndex] : nil

            if isLineComment {
                if character == "\n" {
                    isLineComment = false
                    output.append(character)
                }
                index = nextIndex
                continue
            }

            if isBlockComment {
                if character == "\n" {
                    output.append(character)
                } else if character == "*", nextCharacter == "/" {
                    isBlockComment = false
                    index = string.index(after: nextIndex)
                    continue
                }
                index = nextIndex
                continue
            }

            if isInsideString {
                output.append(character)
                if isEscaping {
                    isEscaping = false
                } else if character == "\\" {
                    isEscaping = true
                } else if character == "\"" {
                    isInsideString = false
                }
                index = nextIndex
                continue
            }

            if character == "\"" {
                isInsideString = true
                output.append(character)
                index = nextIndex
                continue
            }

            if character == "/", nextCharacter == "/" {
                isLineComment = true
                index = string.index(after: nextIndex)
                continue
            }

            if character == "/", nextCharacter == "*" {
                isBlockComment = true
                index = string.index(after: nextIndex)
                continue
            }

            output.append(character)
            index = nextIndex
        }

        return output
    }

    private static func removeTrailingCommas(from string: String) -> String {
        let characters = Array(string)
        var output = ""
        var index = 0
        var isInsideString = false
        var isEscaping = false

        while index < characters.count {
            let character = characters[index]

            if isInsideString {
                output.append(character)
                if isEscaping {
                    isEscaping = false
                } else if character == "\\" {
                    isEscaping = true
                } else if character == "\"" {
                    isInsideString = false
                }
                index += 1
                continue
            }

            if character == "\"" {
                isInsideString = true
                output.append(character)
                index += 1
                continue
            }

            if character == "," {
                var lookahead = index + 1
                while lookahead < characters.count, characters[lookahead].isWhitespace {
                    lookahead += 1
                }

                if lookahead < characters.count, characters[lookahead] == "}" || characters[lookahead] == "]" {
                    index += 1
                    continue
                }
            }

            output.append(character)
            index += 1
        }

        return output
    }
}

struct TOMLHookConfigParser {
    struct TOMLHookEntry: Equatable {
        let event: String
        let command: String
        let matcher: String?
        let timeout: Int?
    }

    enum TOMLSegment: Equatable {
        case text(String)
        case hook(TOMLHookEntry)
    }

    static func parse(_ content: String) -> [TOMLSegment] {
        var segments: [TOMLSegment] = []
        let lines = content.components(separatedBy: .newlines)
        var textBuffer: [String] = []
        var currentHookFields: [String: String] = [:]
        var isInHooksBlock = false

        func flushText() {
            if !textBuffer.isEmpty {
                segments.append(.text(textBuffer.joined(separator: "\n")))
                textBuffer = []
            }
        }

        func flushHook() {
            if let entry = makeEntry(from: currentHookFields) {
                segments.append(.hook(entry))
            }
            currentHookFields = [:]
            isInHooksBlock = false
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("[[hooks]]") {
                if isInHooksBlock {
                    flushHook()
                }
                flushText()
                isInHooksBlock = true
                currentHookFields = [:]
                continue
            }

            if isInHooksBlock,
               (trimmed.hasPrefix("[[") && !trimmed.hasPrefix("[[hooks]]"))
                || (trimmed.hasPrefix("[") && !trimmed.hasPrefix("[[")) {
                flushHook()
                textBuffer.append(line)
                continue
            }

            if isInHooksBlock {
                if let (key, value) = parseKeyValue(line) {
                    currentHookFields[key] = value
                }
                // Blank lines inside hooks are ignored; they don't terminate the block
            } else {
                textBuffer.append(line)
            }
        }

        if isInHooksBlock {
            flushHook()
        }
        flushText()

        return segments
    }

    static func rebuild(segments: [TOMLSegment], newHooks: [TOMLHookEntry]) -> String {
        var output = ""
        var hasTrailingNewline = false

        for segment in segments {
            switch segment {
            case .text(let text):
                if !output.isEmpty, !hasTrailingNewline {
                    output += "\n"
                }
                output += text
                hasTrailingNewline = text.hasSuffix("\n") || text.isEmpty
            case .hook(let entry):
                if !islandManaged(entry) {
                    if !output.isEmpty, !hasTrailingNewline {
                        output += "\n"
                    }
                    output += renderHook(entry)
                    hasTrailingNewline = true
                }
            }
        }

        for entry in newHooks {
            if !output.isEmpty, !hasTrailingNewline {
                output += "\n"
            }
            output += renderHook(entry)
            hasTrailingNewline = true
        }

        return output
    }

    static func containsManagedHooks(_ content: String) -> Bool {
        parse(content).contains { segment in
            if case .hook(let entry) = segment {
                return islandManaged(entry)
            }
            return false
        }
    }

    static func islandManaged(_ entry: TOMLHookEntry) -> Bool {
        entry.command.contains("ping-island-bridge")
    }

    static func makeEntry(from fields: [String: String]) -> TOMLHookEntry? {
        guard let event = fields["event"] else { return nil }
        let command = fields["command"] ?? ""
        let matcher = fields["matcher"]
        let timeout = fields["timeout"].flatMap(Int.init)
        return TOMLHookEntry(event: event, command: command, matcher: matcher, timeout: timeout)
    }

    static func parseKeyValue(_ line: String) -> (key: String, value: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let eqIndex = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<eqIndex].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        var rawValue = trimmed[trimmed.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
        // Strip inline TOML comments (simple heuristic: unquoted #)
        rawValue = stripInlineComment(rawValue)
        let value = stripTOMLQuotes(rawValue)
        return (key, value)
    }

    static func stripInlineComment(_ value: String) -> String {
        var inString = false
        var stringChar: Character? = nil
        for (index, char) in value.enumerated() {
            if inString {
                if char == stringChar {
                    inString = false
                    stringChar = nil
                }
                continue
            }
            if char == "\"" || char == "'" {
                inString = true
                stringChar = char
                continue
            }
            if char == "#" {
                return value[..<value.index(value.startIndex, offsetBy: index)].trimmingCharacters(in: .whitespaces)
            }
        }
        return value
    }

    static func stripTOMLQuotes(_ value: String) -> String {
        var result = value
        if result.hasPrefix("\""), result.hasSuffix("\"") {
            result = String(result.dropFirst().dropLast())
        } else if result.hasPrefix("'"), result.hasSuffix("'") {
            result = String(result.dropFirst().dropLast())
        }
        return result
    }

    static func renderHook(_ entry: TOMLHookEntry) -> String {
        var lines = ["[[hooks]]"]
        lines.append("event = \"\(entry.event)\"")
        lines.append("command = \"\(entry.command.replacingOccurrences(of: "\"", with: "\\\""))\"")
        if let matcher = entry.matcher {
            lines.append("matcher = \"\(matcher.replacingOccurrences(of: "\"", with: "\\\""))\"")
        }
        if let timeout = entry.timeout {
            lines.append("timeout = \(timeout)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

