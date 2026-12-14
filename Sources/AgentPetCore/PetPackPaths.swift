import Foundation

/// Path checks for pet packs downloaded from a remote gallery. The slug and the
/// pet.json `spritesheetPath` come from third-party data, so neither may point
/// outside `~/.agentpet/pets/<slug>/`.
public enum PetPackPaths {
    /// A slug is used as one folder name under `pets/`: no separators, no
    /// traversal, no hidden or empty names.
    public static func isSafeSlug(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= 128 else { return false }
        if slug.hasPrefix(".") { return false }
        let banned = CharacterSet(charactersIn: "/\\:\0")
        return slug.unicodeScalars.allSatisfy { !banned.contains($0) && !CharacterSet.controlCharacters.contains($0) }
    }

    /// Resolves a pack-relative file name (for example `spritesheetPath`) to a
    /// URL strictly inside `directory`, or nil when it would escape it.
    /// Only plain relative paths are accepted: no absolute paths, `~`, `..`,
    /// `.` or empty segments, backslashes, colons or control characters.
    public static func resolveFile(_ relative: String, in directory: URL) -> URL? {
        guard !relative.isEmpty, relative.count <= 255 else { return nil }
        if relative.hasPrefix("/") || relative.hasPrefix("~") { return nil }
        let banned = CharacterSet(charactersIn: "\\:\0")
        guard relative.unicodeScalars.allSatisfy({ !banned.contains($0) && !CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let segments = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }

        let base = directory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(relative).standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(prefix) else { return nil }
        // A symlink already sitting inside the pack must not redirect the write:
        // the parent folder must resolve inside the pack, and the file itself
        // must not be a symlink.
        let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let parentPath = parent.path.hasSuffix("/") ? parent.path : parent.path + "/"
        guard parentPath.hasPrefix(prefix) else { return nil }
        if let type = (try? FileManager.default.attributesOfItem(atPath: candidate.path))?[.type] as? FileAttributeType,
           type != .typeRegular {
            return nil
        }
        return candidate
    }
}
