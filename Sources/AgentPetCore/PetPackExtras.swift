import Foundation

/// Validated audio file paths declared by a custom pet pack's `pet.json`.
/// Paths are canonical absolute file paths already verified to reside inside
/// the pack folder (after symlink resolution), have an allowed audio extension,
/// and fit within `PetPackExtras.maxSoundFileBytes`.
public struct PetPackSounds: Equatable, Sendable {
    public let done: String?
    public let waiting: String?

    public static let empty = PetPackSounds(done: nil, waiting: nil)

    public init(done: String? = nil, waiting: String? = nil) {
        self.done = done
        self.waiting = waiting
    }

    public func path(for event: String) -> String? {
        switch event {
        case "done": return done
        case "waiting": return waiting
        default: return nil
        }
    }
}

/// Optional per-pet personality and alert audio loaded from `pet.json`.
/// Every field is optional and backwards-compatible with existing packs.
public struct PetPackExtras: Equatable, Sendable {
    public static let allowedSoundExtensions: Set<String> = ["m4a", "mp3", "wav", "aiff"]
    public static let maxSoundFileBytes: Int = 1_048_576 // 1 MB per clip
    public static let maxLinesPerCategory: Int = 20
    public static let maxLineLength: Int = 120
    public static let maxTapReactionTiers: Int = 3
    public static let supportedMessageKeys: Set<String> = [
        "working", "waiting", "done", "celebrate", "idle", "break",
    ]

    public static let empty = PetPackExtras(messages: [:], tapReactions: [], sounds: .empty)

    /// Mood/category key (`working`, `waiting`, `done`, `celebrate`, `idle`, `break`)
    /// mapped to sanitized plain-text lines.
    public let messages: [String: [String]]
    /// Up to 3 intensity tiers of plain-text tap reaction lines.
    public let tapReactions: [[String]]
    /// Validated per-event alert sound paths inside the pack folder.
    public let sounds: PetPackSounds

    public init(
        messages: [String: [String]] = [:],
        tapReactions: [[String]] = [],
        sounds: PetPackSounds = .empty
    ) {
        self.messages = messages
        self.tapReactions = tapReactions
        self.sounds = sounds
    }

    public func messages(for key: String) -> [String]? {
        guard let lines = messages[key], !lines.isEmpty else { return nil }
        return lines
    }

    // MARK: - Manifest Decoding

    /// The manifest as untyped JSON, so each optional field is read on its own
    /// and one wrongly typed field doesn't drop the rest of the pack (same as
    /// the Windows/Linux loaders).
    private static func manifestObject(from data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The string items of a JSON array; anything else is skipped.
    private static func stringItems(_ value: Any?) -> [String] {
        guard let items = value as? [Any] else { return [] }
        return items.compactMap { $0 as? String }
    }

    /// Parses optional `messages`, `tapReactions`, and `sounds` fields from a
    /// `pet.json` payload. Invalid or missing fields are ignored so a malformed
    /// optional field never prevents the pet spritesheet from loading.
    public static func load(from manifestData: Data, packDirectory: URL) -> PetPackExtras {
        guard let raw = manifestObject(from: manifestData) else {
            return .empty
        }

        var cleanMessages: [String: [String]] = [:]
        if let rawMsgs = raw["messages"] as? [String: Any] {
            for (key, lines) in rawMsgs where supportedMessageKeys.contains(key) {
                let sanitized = sanitizeLines(stringItems(lines))
                if !sanitized.isEmpty {
                    cleanMessages[key] = sanitized
                }
            }
        }

        var cleanTiers: [[String]] = []
        if let rawTiers = raw["tapReactions"] as? [Any] {
            for tier in rawTiers.prefix(maxTapReactionTiers) {
                let sanitized = sanitizeLines(stringItems(tier))
                if !sanitized.isEmpty {
                    cleanTiers.append(sanitized)
                }
            }
        }

        let rawSounds = raw["sounds"] as? [String: Any]
        let sounds = PetPackSounds(
            done: resolvePackSoundPath(rawSounds?["done"] as? String, in: packDirectory),
            waiting: resolvePackSoundPath(rawSounds?["waiting"] as? String, in: packDirectory)
        )

        return PetPackExtras(messages: cleanMessages, tapReactions: cleanTiers, sounds: sounds)
    }

    /// Extracts raw relative sound paths declared in `pet.json` (used by remote
    /// installers before files are written to disk). Only paths passing
    /// `isSafeRelativeSoundPath` are returned.
    public static func declaredSoundRelativePaths(from manifestData: Data) -> [String] {
        guard let raw = manifestObject(from: manifestData),
              let sounds = raw["sounds"] as? [String: Any] else {
            return []
        }
        var result: [String] = []
        for candidate in ["done", "waiting"].compactMap({ sounds[$0] as? String }) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if isSafeRelativeSoundPath(trimmed), !result.contains(trimmed) {
                result.append(trimmed)
            }
        }
        return result
    }

    // MARK: - Plain-text Sanitization

    /// Sanitizes a single bubble or tap reaction line to plain text:
    /// collapses newlines/tabs into single spaces, drops other control
    /// characters, trims surrounding whitespace, and caps length at
    /// `maxLineLength` characters.
    public static func sanitizePlainText(_ raw: String) -> String? {
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLineLength))
        var lastWasSpace = false

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || v == 0x2028 || v == 0x2029 {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            // Drop C0/C1 control characters, DEL, bidi overrides/isolates/marks, and zero-width characters.
            if v < 0x20
                || v == 0x7F
                || (v >= 0x80 && v <= 0x9F)
                || v == 0x061C
                || (v >= 0x200B && v <= 0x200F)
                || (v >= 0x202A && v <= 0x202E)
                || v == 0x2060
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0xFEFF {
                continue
            }
            if scalar == " " {
                if !lastWasSpace {
                    scalars.append(" ")
                    lastWasSpace = true
                }
            } else {
                scalars.append(scalar)
                lastWasSpace = false
            }
        }

        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > maxLineLength {
            return String(cleaned.prefix(maxLineLength)).trimmingCharacters(in: .whitespaces)
        }
        return cleaned
    }

    /// Sanitizes an array of plain-text lines, dropping blanks and capping count
    /// at `maxLinesPerCategory`.
    public static func sanitizeLines(_ raw: [String]?) -> [String] {
        guard let raw else { return [] }
        var out: [String] = []
        for line in raw {
            if out.count >= maxLinesPerCategory { break }
            if let clean = sanitizePlainText(line) {
                out.append(clean)
            }
        }
        return out
    }

    // MARK: - Sound Path Security Validation

    /// Validates that a declared sound path is a safe relative path with an
    /// allowed audio extension (`m4a`, `mp3`, `wav`, `aiff`), containing no
    /// traversal segments, drive prefixes, schemes, or control characters.
    public static func isSafeRelativeSoundPath(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("\\"),
              !trimmed.contains(":"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." { return false }
        }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        return allowedSoundExtensions.contains(ext)
    }

    /// Resolves a relative sound path strictly inside `packDirectory` after
    /// resolving symlinks, checking allowed audio extension on both declared
    /// and resolved paths, regular-file status, and the 1 MB file size cap.
    public static func resolvePackSoundPath(
        _ relativePath: String?,
        in packDirectory: URL,
        maxBytes: Int = maxSoundFileBytes
    ) -> String? {
        guard let raw = relativePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              isSafeRelativeSoundPath(raw) else {
            return nil
        }

        let fm = FileManager.default
        let resolvedPackDir = packDirectory.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedPackDir.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        let candidate = resolvedPackDir.appendingPathComponent(raw)
        // Must exist on disk before resolving symlinks (resolvingSymlinksInPath
        // leaves non-existent final components unresolved).
        guard fm.fileExists(atPath: candidate.path) else { return nil }

        let resolvedFile = candidate.resolvingSymlinksInPath().standardizedFileURL
        let packPrefix = resolvedPackDir.path.hasSuffix("/")
            ? resolvedPackDir.path
            : resolvedPackDir.path + "/"
        guard resolvedFile.path.hasPrefix(packPrefix) else {
            return nil
        }

        let resolvedExt = resolvedFile.pathExtension.lowercased()
        guard allowedSoundExtensions.contains(resolvedExt) else {
            return nil
        }

        guard let attrs = try? fm.attributesOfItem(atPath: resolvedFile.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = attrs[.size] as? NSNumber,
              size.intValue > 0,
              size.intValue <= maxBytes else {
            return nil
        }

        return resolvedFile.path
    }

    // MARK: - Precedence Helpers (User Setting -> Pet Pack -> Built-in Default)

    /// Resolves effective bubble lines following:
    /// 1. User custom setting (when non-empty)
    /// 2. Active pet pack `messages` (when non-empty)
    /// 3. Built-in default lines
    public static func resolveLines(
        userCustom: [String]?,
        packLines: [String]?,
        builtIn: [String]
    ) -> [String] {
        if let user = nonEmptyTrimmed(userCustom) { return user }
        if let pack = nonEmptyTrimmed(packLines) { return pack }
        return builtIn
    }

    /// Resolves tap reaction lines for `tier` (0, 1, 2):
    /// Active pet pack `tapReactions` (clamping tier when pack declares fewer
    /// tiers) -> Built-in default tiers.
    public static func resolveTapReactionLines(
        tier: Int,
        packTiers: [[String]]?,
        builtInTiers: [[String]]
    ) -> [String] {
        let clampedTier = max(0, tier)
        if let packTiers, !packTiers.isEmpty {
            let idx = min(clampedTier, packTiers.count - 1)
            if let lines = nonEmptyTrimmed(packTiers[idx]) {
                return lines
            }
        }
        guard !builtInTiers.isEmpty else { return [] }
        let idx = min(clampedTier, builtInTiers.count - 1)
        return builtInTiers[idx]
    }

    /// Resolves effective alert sound file path following:
    /// 1. User uploaded custom sound (when non-empty and exists on disk)
    /// 2. Active pet pack sound (when non-empty and exists on disk)
    /// 3. `nil` (caller plays the built-in system sound)
    public static func resolveSoundPath(
        userCustomPath: String?,
        packSoundPath: String?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        if let user = userCustomPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !user.isEmpty, fileExists(user) {
            return user
        }
        if let pack = packSoundPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pack.isEmpty, fileExists(pack) {
            return pack
        }
        return nil
    }

    private static func nonEmptyTrimmed(_ lines: [String]?) -> [String]? {
        let filtered = (lines ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return filtered.isEmpty ? nil : filtered
    }
}
