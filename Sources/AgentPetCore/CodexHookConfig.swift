import Foundation

public enum CodexHookConfigError: LocalizedError, Equatable {
    case unsupportedLayout

    public var errorDescription: String? {
        "Codex config.toml has an unsupported layout; set hooks = true in the [features] table manually and try again."
    }
}

/// Ensures Codex's hook feature is enabled in `~/.codex/config.toml`. Codex only
/// reads our `~/.codex/hooks.json` when hooks are on. They are on by default on
/// recent Codex, but older versions need `[features] hooks = true` (the key
/// `codex_hooks` is a deprecated alias). We set it conservatively so the
/// integration works regardless of version, without touching any other config.
///
/// The string transform is pure (and tested); `enableHooksOnDisk` wraps it with
/// atomic file IO. It never adds a duplicate key and never edits unrelated keys.
public enum CodexHookConfig {
    public static func defaultConfigPath() -> String {
        NSHomeDirectory() + "/.codex/config.toml"
    }

    /// Keep statement-opening lines at their original indices, but hide lines
    /// inside multiline values so their contents cannot masquerade as TOML keys
    /// or table headers. Comments and single-line strings cannot open a value.
    private static func statementLines(_ lines: [String]) throws -> [String] {
        var quote: UInt8?
        var multiline = false
        var result: [String] = []
        for line in lines {
            result.append(multiline ? "" : line)
            let bytes = Array(line.utf8)
            var i = 0
            while i < bytes.count {
                let byte = bytes[i]
                if let delimiter = quote {
                    if delimiter == 34, byte == 92 {
                        // An escaped quote is content, not a closing delimiter.
                        // Skipping pairs also handles even/odd backslash runs.
                        i += 2
                    } else if byte == delimiter {
                        var end = i + 1
                        if multiline {
                            while end < bytes.count, bytes[end] == delimiter { end += 1 }
                        }
                        if !multiline || end - i >= 3 {
                            quote = nil
                            multiline = false
                        }
                        i = end
                    } else {
                        i += 1
                    }
                } else if byte == 35 { // comment
                    break
                } else if byte == 34 || byte == 39 {
                    quote = byte
                    multiline = i + 2 < bytes.count && bytes[i + 1] == byte && bytes[i + 2] == byte
                    i += multiline ? 3 : 1
                } else {
                    i += 1
                }
            }
            if quote != nil, !multiline { throw CodexHookConfigError.unsupportedLayout }
        }
        guard quote == nil else { throw CodexHookConfigError.unsupportedLayout }
        return result
    }

    /// Finds only the top-level features table, including quoted names and
    /// trailing comments. Nested tables end its body just like unrelated ones.
    private static func featuresBody(_ lines: [String]) -> (header: Int, end: Int)? {
        let pattern = #"^\s*\[\s*(?:features|"features"|'features')\s*\]\s*(?:#.*)?$"#
        guard let header = lines.firstIndex(where: { $0.range(of: pattern, options: .regularExpression) != nil }) else { return nil }
        var end = header + 1
        while end < lines.count, !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("[") { end += 1 }
        return (header, end)
    }

    private static func hooksValueRange(_ line: String) -> Range<String.Index>? {
        let pattern = #"^\s*(?:hooks|"hooks"|'hooks')\s*=\s*(true|false)\s*(?:#.*)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return Range(match.range(at: 1), in: line)
    }

    /// Only the modern `features.hooks` flag counts. The deprecated alias is
    /// ignored by recent Codex, and unrelated tables may have their own hooks.
    static func alreadyEnabled(_ toml: String) -> Bool {
        guard let lines = try? statementLines(toml.components(separatedBy: "\n")) else { return false }
        guard let body = featuresBody(lines) else { return false }
        return (body.header + 1..<body.end).contains { index in
            hooksValueRange(lines[index]).map { lines[index][$0] == "true" } ?? false
        }
    }

    /// Returns `toml` with hooks enabled, or `nil` only if already enabled.
    /// Throws when the layout cannot safely be edited, rather than reporting a
    /// successful install while Codex would still ignore hooks.json.
    public static func enableHooks(in toml: String) throws -> String? {
        var lines = toml.components(separatedBy: "\n")
        let statements = try statementLines(lines)

        // simplify: root inline/dotted features still need a full TOML parser.
        // Refuse them rather than risk adding a duplicate table.
        let rootEnd = statements.firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.count
        let rootFeature = #"^\s*(?:features|"features"|'features')\s*[.=]"#
        if statements[..<rootEnd].contains(where: { $0.range(of: rootFeature, options: .regularExpression) != nil }) {
            throw CodexHookConfigError.unsupportedLayout
        }

        if let body = featuresBody(statements) {
            for i in body.header + 1..<body.end {
                let hooksKey = #"^\s*(?:hooks|"hooks"|'hooks')\s*[.=]"#
                if statements[i].range(of: hooksKey, options: .regularExpression) != nil,
                   hooksValueRange(statements[i]) == nil { throw CodexHookConfigError.unsupportedLayout }
                if let range = hooksValueRange(statements[i]) {
                    if lines[i][range] == "true" { return nil }
                    lines[i].replaceSubrange(range, with: "true")
                    return lines.joined(separator: "\n")
                }
            }
            lines.insert("hooks = true", at: body.header + 1)
            return lines.joined(separator: "\n")
        }

        // Otherwise append a new [features] table.
        var result = toml
        if !result.isEmpty && !result.hasSuffix("\n") { result += "\n" }
        result += "\n[features]\nhooks = true\n"
        return result
    }

    /// Reads the config (empty if missing), enables hooks if needed, and writes
    /// it back atomically. No-op if already enabled.
    public static func enableHooksOnDisk(path: String = defaultConfigPath()) throws {
        let existing: String
        do {
            existing = try String(contentsOfFile: path, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            existing = ""
        }
        guard let updated = try enableHooks(in: existing) else { return }
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(updated.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Enable the feature before creating the installation marker (hooks.json).
    /// If config.toml cannot be read or edited, leave any existing hooks intact.
    public static func installToDisk(command: String, settingsPath: String, events: [String]) throws {
        let configPath = ((settingsPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("config.toml")
        // Validate hooks.json too before changing either file.
        let settings = try HookInstaller.readSettings(path: settingsPath)
        try enableHooksOnDisk(path: configPath)
        try HookInstaller.writeSettings(HookInstaller.install(into: settings, command: command, events: events),
                                        path: settingsPath)
    }
}
