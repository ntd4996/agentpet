import XCTest
@testable import AgentPetCore

final class CodexHookConfigTests: XCTestCase {
    func testEmptyConfigAddsFeaturesTable() throws {
        let out = try CodexHookConfig.enableHooks(in: "")
        XCTAssertEqual(out, "\n[features]\nhooks = true\n")
        XCTAssertTrue(CodexHookConfig.alreadyEnabled(out!))
    }

    func testAlreadyEnabledHooksIsNoOp() throws {
        XCTAssertNil(try CodexHookConfig.enableHooks(in: "[features]\nhooks = true\n"))
    }

    func testCodexHooksAliasAloneStillAddsModernKey() throws {
        // `codex_hooks` is a deprecated alias recent Codex (Desktop 5.x) ignores,
        // so a config with only that must still get a real `hooks = true`.
        let out = try CodexHookConfig.enableHooks(in: "[features]\ncodex_hooks = true\n")
        XCTAssertNotNil(out)
        XCTAssertTrue(out!.contains("hooks = true"))
        XCTAssertTrue(CodexHookConfig.alreadyEnabled(out!))
    }

    func testFlipsHooksFalseToTrue() throws {
        let out = try CodexHookConfig.enableHooks(in: "[features]\nhooks = false\n")
        XCTAssertEqual(out, "[features]\nhooks = true\n")
    }

    func testFlipsCodexHooksFalseToTrueWithoutDuplicate() throws {
        let out = try CodexHookConfig.enableHooks(in: "[features]\ncodex_hooks = false\n")!
        XCTAssertEqual(out.components(separatedBy: "true").count - 1, 1, "exactly one truthy flag, no duplicate")
        XCTAssertTrue(CodexHookConfig.alreadyEnabled(out))
    }

    func testInsertsUnderExistingFeaturesPreservingOtherKeys() throws {
        let out = try CodexHookConfig.enableHooks(in: "model = \"o3\"\n\n[features]\nweb_search = true\n")!
        XCTAssertTrue(out.contains("hooks = true"))
        XCTAssertTrue(out.contains("web_search = true"), "existing key kept")
        XCTAssertTrue(out.contains("model = \"o3\""), "unrelated key kept")
        XCTAssertTrue(CodexHookConfig.alreadyEnabled(out))
    }

    func testAppendsFeaturesWhenAbsentPreservingContent() throws {
        let out = try CodexHookConfig.enableHooks(in: "model = \"o3\"")!
        XCTAssertTrue(out.contains("model = \"o3\""))
        XCTAssertTrue(out.contains("[features]"))
        XCTAssertTrue(out.contains("hooks = true"))
    }

    func testCommentedFeaturesHeaderDoesNotCreateDuplicateTable() throws {
        let source = "[features] # comment\nweb_search = true\n"
        XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), "[features] # comment\nhooks = true\nweb_search = true\n")
    }

    func testOnlyFeaturesHooksCanBeFlippedOrCountAsEnabled() throws {
        for value in ["false", "true"] {
            let source = "[other]\nhooks = \(value)\n[features]\nweb_search = true\n"
            XCTAssertFalse(CodexHookConfig.alreadyEnabled(source))
            XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), "[other]\nhooks = \(value)\n[features]\nhooks = true\nweb_search = true\n")
        }
    }

    func testRootAndNestedHooksDoNotHideFeaturesFlag() throws {
        let source = "hooks = true\n[features.extra]\nhooks = true\n"
        XCTAssertFalse(CodexHookConfig.alreadyEnabled(source))
        XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), source + "\n[features]\nhooks = true\n")
    }

    func testQuotedAndSpacedFeaturesHeadersAreRecognized() throws {
        for header in ["[\"features\"] # flags", "['features']", "[ features ]\r"] {
            let source = "\(header)\nweb_search = true\n"
            XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), "\(header)\nhooks = true\nweb_search = true\n")
        }
    }

    func testExistingFeaturesFlagKeepsInlineCommentAndOtherTable() throws {
        let source = "[features] # flags\n  hooks\t= false # disabled\n[other]\nhooks = false\n"
        XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), "[features] # flags\n  hooks\t= true # disabled\n[other]\nhooks = false\n")
    }

    func testQuotedHooksKeyIsNotDuplicated() throws {
        XCTAssertEqual(try CodexHookConfig.enableHooks(in: "[features]\n\"hooks\" = false\n"), "[features]\n\"hooks\" = true\n")
        XCTAssertNil(try CodexHookConfig.enableHooks(in: "['features']\n'hooks' = true # active\n"))
    }

    func testUnsupportedFeaturesLayoutsThrow() throws {
        for source in [
            "features = { hooks = false }\n",
            "features.hooks = false\n",
            "[features]\nhooks = 'custom'\n",
            "[features]\nhooks.extra = true\n",
            "developer_instructions = \"\"\"\nunfinished\n",
            "developer_instructions = '''\nunfinished\n",
        ] {
            XCTAssertThrowsError(try CodexHookConfig.enableHooks(in: source)) {
                XCTAssertEqual($0 as? CodexHookConfigError, .unsupportedLayout)
                XCTAssertTrue($0.localizedDescription.contains("config.toml"))
                XCTAssertTrue($0.localizedDescription.contains("[features]"))
            }
        }
    }

    func testMultilineStringsDoNotHideOrInventFeaturesTables() throws {
        for delimiter in ["\"\"\"", "'''"] {
            for content in ["instructions", "[features]\nhooks = true", "[features]\nhooks = false"] {
                let instructions = "developer_instructions = \(delimiter)\n\(content)\n\(delimiter)\n"
                for suffix in ["", "[features]\nweb_search = true\n", "[features]\nhooks = false\n"] {
                    let source = instructions + suffix
                    XCTAssertFalse(CodexHookConfig.alreadyEnabled(source))
                    let out = try XCTUnwrap(try CodexHookConfig.enableHooks(in: source))
                    XCTAssertTrue(out.hasPrefix(instructions), "instructions must be byte-for-byte intact")
                    XCTAssertTrue(CodexHookConfig.alreadyEnabled(out))
                    XCTAssertNil(try CodexHookConfig.enableHooks(in: out), "enabling twice is a no-op")
                }
            }
        }
    }

    func testMultilineStringsInsideFeaturesDoNotEndItsBody() throws {
        for delimiter in ["\"\"\"", "'''"] {
            let source = "[features]\ndescription = \(delimiter)\n[other]\nhooks = true\n\(delimiter)\nhooks = false # real flag\n"
            XCTAssertFalse(CodexHookConfig.alreadyEnabled(source))
            XCTAssertEqual(try CodexHookConfig.enableHooks(in: source),
                           source.replacingOccurrences(of: "false # real flag", with: "true # real flag"))
        }
    }

    func testEscapedQuotesInBasicMultilineStringsDoNotCloseThem() throws {
        let source = "developer_instructions = \"\"\"\n" + #"escaped \"\"\" and \""" stay in the string"# + "\n[features]\nhooks = true\n\"\"\"\n"
        XCTAssertFalse(CodexHookConfig.alreadyEnabled(source))
        XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), source + "\n[features]\nhooks = true\n")
    }

    func testEvenBackslashesAndExtraClosingQuotesEndMultilineStrings() throws {
        for delimiter in ["\"\"\"", "'''"] {
            for extraQuotes in 0...2 {
                let source = "developer_instructions = \(delimiter)\ntext \\\\\(delimiter)" +
                    String(repeating: String(delimiter.first!), count: extraQuotes) + "\n[features]\nhooks = false\n"
                XCTAssertEqual(try CodexHookConfig.enableHooks(in: source),
                               source.replacingOccurrences(of: "hooks = false", with: "hooks = true"))
            }
        }
    }

    func testSingleLineMultilineValuesAndCommentsKeepFollowingTableVisible() throws {
        for delimiter in ["\"\"\"", "'''"] {
            let source = "description = \(delimiter)text # not a comment\(delimiter) # \(delimiter)\n[features]\nhooks = false\n"
            XCTAssertEqual(try CodexHookConfig.enableHooks(in: source),
                           source.replacingOccurrences(of: "hooks = false", with: "hooks = true"))
        }
    }

    func testTripleQuotesInCommentsAndSingleLineStringsAreNotDelimiters() throws {
        for source in ["# \"\"\" and '''\n", "description = '\"\"\"'\n", "description = \"'''\"\n"] {
            XCTAssertEqual(try CodexHookConfig.enableHooks(in: source), source + "\n[features]\nhooks = true\n")
        }
    }

    func testCommentedFlagIsNotTreatedAsEnabled() throws {
        XCTAssertFalse(CodexHookConfig.alreadyEnabled("# hooks = true\n"))
    }

    private func temporaryCodexDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func testInstallEnablesMissingConfigBeforeRegisteringHooks() throws {
        let directory = try temporaryCodexDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hooks = directory.appendingPathComponent("hooks.json")
        let config = directory.appendingPathComponent("config.toml")
        try CodexHookConfig.installToDisk(command: "agentpet hook --agent codex", settingsPath: hooks.path, events: ["Stop"])
        XCTAssertTrue(CodexHookConfig.alreadyEnabled(try String(contentsOf: config, encoding: .utf8)))
        XCTAssertTrue(HookInstaller.isInstalledOnDisk(path: hooks.path, events: ["Stop"]))
    }

    func testFailedInstallNeverCreatesOrModifiesHooks() throws {
        let directory = try temporaryCodexDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hooks = directory.appendingPathComponent("hooks.json")
        let config = directory.appendingPathComponent("config.toml")
        for source in ["features = { hooks = false }\n", "[features]\nhooks = 'custom'\n"] {
            try Data(source.utf8).write(to: config)
            XCTAssertThrowsError(try CodexHookConfig.installToDisk(command: "agentpet hook --agent codex",
                                                                  settingsPath: hooks.path, events: ["Stop"]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: hooks.path))
            XCTAssertFalse(HookInstaller.isInstalledOnDisk(path: hooks.path, events: ["Stop"]))
            let original = #"{"hooks":{"Stop":[{"hooks":[{"command":"echo foreign"}]}]}}"#
            try Data(original.utf8).write(to: hooks)
            XCTAssertThrowsError(try CodexHookConfig.installToDisk(command: "agentpet hook --agent codex",
                                                                  settingsPath: hooks.path, events: ["Stop"]))
            XCTAssertEqual(try String(contentsOf: hooks, encoding: .utf8), original)
            XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), source)
            try FileManager.default.removeItem(at: hooks)
        }
    }

    func testUnreadableConfigDoesNotGetReplacedOrCreateHooks() throws {
        let directory = try temporaryCodexDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hooks = directory.appendingPathComponent("hooks.json")
        let config = directory.appendingPathComponent("config.toml")
        let bytes = Data([0xff])
        try bytes.write(to: config)
        XCTAssertThrowsError(try CodexHookConfig.installToDisk(command: "agentpet hook --agent codex",
                                                              settingsPath: hooks.path, events: ["Stop"]))
        XCTAssertEqual(try Data(contentsOf: config), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hooks.path))
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
        XCTAssertThrowsError(try CodexHookConfig.installToDisk(command: "agentpet hook --agent codex",
                                                              settingsPath: hooks.path, events: ["Stop"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hooks.path))
    }

    func testInvalidHooksDoesNotModifyConfig() throws {
        let directory = try temporaryCodexDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hooks = directory.appendingPathComponent("hooks.json")
        let config = directory.appendingPathComponent("config.toml")
        let source = "[features]\nhooks = false\n"
        try Data(source.utf8).write(to: config)
        try Data("not json".utf8).write(to: hooks)
        XCTAssertThrowsError(try CodexHookConfig.installToDisk(command: "agentpet hook --agent codex",
                                                              settingsPath: hooks.path, events: ["Stop"]))
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), source)
        XCTAssertEqual(try String(contentsOf: hooks, encoding: .utf8), "not json")
    }
}
