import XCTest
@testable import AgentPetCore

final class PetPackExtrasTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentpet-pack-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testOptionalFieldsMissingReturnsEmpty() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let json = #"{"id":"cat","displayName":"Cat","spritesheetPath":"sheet.png"}"#
        let extras = PetPackExtras.load(from: Data(json.utf8), packDirectory: dir)
        XCTAssertEqual(extras, .empty)
    }

    func testWronglyTypedFieldKeepsTheRestOfThePack() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("audio-bytes".utf8).write(to: dir.appendingPathComponent("waiting.wav"))

        let json = #"""
        {"messages":{"done":"not a list","idle":["ok",5]},
         "tapReactions":["not a tier",["tap"]],
         "sounds":{"done":3,"waiting":"waiting.wav"}}
        """#
        let extras = PetPackExtras.load(from: Data(json.utf8), packDirectory: dir)
        XCTAssertEqual(extras.messages, ["idle": ["ok"]])
        XCTAssertEqual(extras.tapReactions, [["tap"]])
        XCTAssertNil(extras.sounds.done)
        XCTAssertNotNil(extras.sounds.waiting)
        XCTAssertEqual(PetPackExtras.declaredSoundRelativePaths(from: Data(json.utf8)), ["waiting.wav"])

        let wrongSounds = Data(#"{"messages":{"idle":["ok"]},"sounds":3}"#.utf8)
        XCTAssertEqual(PetPackExtras.load(from: wrongSounds, packDirectory: dir).messages, ["idle": ["ok"]])
        XCTAssertEqual(PetPackExtras.declaredSoundRelativePaths(from: wrongSounds), [])
    }

    func testPlainTextSanitizationAndCaps() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let longLine = String(repeating: "a", count: 200)
        let manyLines = (1...30).map { "Line \($0)" }
        let manifest: [String: Any] = [
            "id": "cat",
            "displayName": "Cat",
            "spritesheetPath": "sheet.png",
            "messages": [
                "done": ["  Hello\nworld\t!\u{0007}  ", "Line\u{2028}A\u{2029}B\u{202E}C\u{200B}\u{FEFF}", "   ", "\r\n", longLine],
                "idle": manyLines,
                "unknownKey": ["Ignored"],
            ],
            "tapReactions": [
                ["Tap 1\nline"],
                ["Tap 2"],
                ["Tap 3"],
                ["Tier 4 should be ignored"],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest)
        let extras = PetPackExtras.load(from: data, packDirectory: dir)

        XCTAssertEqual(extras.messages["done"], [
            "Hello world !",
            "Line A BC",
            String(repeating: "a", count: PetPackExtras.maxLineLength),
        ])
        XCTAssertEqual(extras.messages["idle"]?.count, PetPackExtras.maxLinesPerCategory)
        XCTAssertNil(extras.messages["unknownKey"])
        XCTAssertEqual(extras.tapReactions.count, PetPackExtras.maxTapReactionTiers)
        XCTAssertEqual(extras.tapReactions[0], ["Tap 1 line"])
    }

    func testSoundPathValidationAllowsValidClipsAndRejectsUnsafePaths() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let packDir = root.appendingPathComponent("my-pet")
        let soundsDir = packDir.appendingPathComponent("sounds")
        try FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)

        // Valid files for all 4 allowed audio extensions.
        for ext in ["m4a", "mp3", "wav", "aiff"] {
            let file = soundsDir.appendingPathComponent("clip.\(ext)")
            try Data("audio-bytes".utf8).write(to: file)
            let resolved = PetPackExtras.resolvePackSoundPath("sounds/clip.\(ext)", in: packDir)
            XCTAssertNotNil(resolved, "Expected .\(ext) to be accepted")
        }

        // Disallowed extension.
        let txtFile = soundsDir.appendingPathComponent("notes.txt")
        try Data("not audio".utf8).write(to: txtFile)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("sounds/notes.txt", in: packDir))

        let oggFile = soundsDir.appendingPathComponent("clip.ogg")
        try Data("ogg".utf8).write(to: oggFile)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("sounds/clip.ogg", in: packDir))

        // Path traversal and absolute paths.
        let outsideFile = root.appendingPathComponent("secret.wav")
        try Data("outside".utf8).write(to: outsideFile)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("../secret.wav", in: packDir))
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("sounds/../../secret.wav", in: packDir))
        XCTAssertNil(PetPackExtras.resolvePackSoundPath(outsideFile.path, in: packDir))
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("~/secret.wav", in: packDir))
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("C:\\secret.wav", in: packDir))
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("https://example.com/a.mp3", in: packDir))
        XCTAssertFalse(PetPackExtras.isSafeRelativeSoundPath("a.wav:x.mp3"))
        XCTAssertFalse(PetPackExtras.isSafeRelativeSoundPath("sounds/clip:stream.wav"))
    }

    func testSoundPathValidationBlocksSymlinkEscapeAndAllowsInPackSymlink() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let packDir = root.appendingPathComponent("pet-a")
        let soundsDir = packDir.appendingPathComponent("sounds")
        try FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)

        let outside = root.appendingPathComponent("outside.m4a")
        try Data("outside-audio".utf8).write(to: outside)
        let escapeLink = soundsDir.appendingPathComponent("escape.m4a")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outside)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("sounds/escape.m4a", in: packDir))

        // Symlink to a sibling directory whose name shares the pack prefix ("pet-a-other").
        let siblingDir = root.appendingPathComponent("pet-a-other")
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        let siblingAudio = siblingDir.appendingPathComponent("sneaky.wav")
        try Data("sibling".utf8).write(to: siblingAudio)
        let prefixLink = soundsDir.appendingPathComponent("sibling.wav")
        try FileManager.default.createSymbolicLink(at: prefixLink, withDestinationURL: siblingAudio)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("sounds/sibling.wav", in: packDir))

        // Symlink inside the pack pointing to a disallowed extension must also fail.
        let innerTxt = soundsDir.appendingPathComponent("inner.txt")
        try Data("text".utf8).write(to: innerTxt)
        let disguisedLink = soundsDir.appendingPathComponent("fake.mp3")
        try FileManager.default.createSymbolicLink(at: disguisedLink, withDestinationURL: innerTxt)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("sounds/fake.mp3", in: packDir))

        // Symlink pointing to a valid audio file inside the same pack is allowed.
        let realAudio = soundsDir.appendingPathComponent("real.m4a")
        try Data("good-audio".utf8).write(to: realAudio)
        let safeLink = soundsDir.appendingPathComponent("alias.m4a")
        try FileManager.default.createSymbolicLink(at: safeLink, withDestinationURL: realAudio)
        XCTAssertEqual(
            PetPackExtras.resolvePackSoundPath("sounds/alias.m4a", in: packDir),
            realAudio.resolvingSymlinksInPath().standardizedFileURL.path
        )
    }

    func testSoundFileSizeCap() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let empty = dir.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("empty.wav", in: dir))

        let exactCap = dir.appendingPathComponent("exact.wav")
        try Data(count: PetPackExtras.maxSoundFileBytes).write(to: exactCap)
        XCTAssertNotNil(PetPackExtras.resolvePackSoundPath("exact.wav", in: dir))

        let tooBig = dir.appendingPathComponent("huge.wav")
        try Data(count: PetPackExtras.maxSoundFileBytes + 1).write(to: tooBig)
        XCTAssertNil(PetPackExtras.resolvePackSoundPath("huge.wav", in: dir))
    }

    func testMessageAndTapAndSoundFallbackPrecedence() {
        // Messages: User setting -> Pet pack -> Built-in default.
        XCTAssertEqual(
            PetPackExtras.resolveLines(userCustom: ["User line"], packLines: ["Pack line"], builtIn: ["Default"]),
            ["User line"]
        )
        XCTAssertEqual(
            PetPackExtras.resolveLines(userCustom: ["   "], packLines: ["Pack line"], builtIn: ["Default"]),
            ["Pack line"]
        )
        XCTAssertEqual(
            PetPackExtras.resolveLines(userCustom: nil, packLines: [], builtIn: ["Default"]),
            ["Default"]
        )

        // Tap reactions: Pet pack -> Built-in default (clamps when pack has fewer tiers).
        let builtInTiers = [["B0"], ["B1"], ["B2"]]
        XCTAssertEqual(
            PetPackExtras.resolveTapReactionLines(tier: 2, packTiers: [["P0"]], builtInTiers: builtInTiers),
            ["P0"]
        )
        XCTAssertEqual(
            PetPackExtras.resolveTapReactionLines(tier: 1, packTiers: [["P0"], ["P1"]], builtInTiers: builtInTiers),
            ["P1"]
        )
        XCTAssertEqual(
            PetPackExtras.resolveTapReactionLines(tier: 1, packTiers: nil, builtInTiers: builtInTiers),
            ["B1"]
        )

        // Sounds: User custom -> Pet pack -> nil (built-in system sound).
        let existing: Set<String> = ["/user/done.wav", "/pack/done.m4a"]
        let exists: (String) -> Bool = { existing.contains($0) }
        XCTAssertEqual(
            PetPackExtras.resolveSoundPath(userCustomPath: "/user/done.wav", packSoundPath: "/pack/done.m4a", fileExists: exists),
            "/user/done.wav"
        )
        XCTAssertEqual(
            PetPackExtras.resolveSoundPath(userCustomPath: "", packSoundPath: "/pack/done.m4a", fileExists: exists),
            "/pack/done.m4a"
        )
        // Missing user file falls back to pet pack.
        XCTAssertEqual(
            PetPackExtras.resolveSoundPath(userCustomPath: "/user/missing.wav", packSoundPath: "/pack/done.m4a", fileExists: exists),
            "/pack/done.m4a"
        )
        XCTAssertNil(
            PetPackExtras.resolveSoundPath(userCustomPath: "", packSoundPath: "/pack/missing.m4a", fileExists: exists)
        )
    }
}
