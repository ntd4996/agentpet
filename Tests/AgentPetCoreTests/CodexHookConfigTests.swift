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

    func testExpectedHookHashMatchesCodexVectors() {
        let cmd = "\"/Applications/AgentPet.app/Contents/MacOS/agentpet\" hook --agent codex"
        let entry: [String: Any] = ["type": "command", "command": cmd]
        let group: [String: Any] = ["hooks": [entry]]

        // Verified against real Codex CLI (~/.codex/config.toml) trusted_hash outputs:
        // default 600s timeout for SessionStart, 1s default for SessionEnd & Interrupt.
        XCTAssertEqual(
            CodexHookConfig.expectedHookHash(event: "SessionStart", group: group, entry: entry),
            "sha256:9d40e9e322cf5001a44c44ed3736396c82eb1789f738866bb41dc5dfc199aed1"
        )
        XCTAssertEqual(
            CodexHookConfig.expectedHookHash(event: "SessionEnd", group: group, entry: entry),
            "sha256:bd97c5078bfa26113b94ca7d3ad10f0f031e33943f6693e700bd18045eede7c7"
        )
        XCTAssertEqual(
            CodexHookConfig.expectedHookHash(event: "Interrupt", group: group, entry: entry),
            "sha256:4351c51215d5793ad76182e3fa7e1f8ab4ef6bada49fede28fcfa3b55ad980dd"
        )
    }

    func testTrustedDetectionReturnsFalseWithoutHooksState() {
        let hooks: [String: Any] = [
            "hooks": [
                "SessionStart": [["hooks": [["type": "command", "command": "\"/Applications/AgentPet.app/Contents/MacOS/agentpet\" hook --agent codex"]]]]
            ]
        ]
        XCTAssertFalse(CodexHookConfig.areAgentPetHooksTrusted(
            hooksJSON: hooks,
            configTOML: "[features]\nhooks = true\n",
            hooksPath: "/Users/test/.codex/hooks.json"
        ))
    }

    func testTrustedDetectionMatchesCoexistingHookIndices() throws {
        let hooksPath = "/Users/test/.codex/hooks.json"
        let cmd = "\"/Applications/AgentPet.app/Contents/MacOS/agentpet\" hook --agent codex"
        let agentPetEntry: [String: Any] = ["type": "command", "command": cmd]
        let agentPetGroup: [String: Any] = ["hooks": [agentPetEntry]]
        let hooks: [String: Any] = [
            "hooks": [
                "SessionStart": [
                    ["hooks": [["type": "command", "command": "other-tool hook"]]],
                    agentPetGroup,
                ],
                "UserPromptSubmit": [agentPetGroup],
            ]
        ]
        let sessionStartHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(event: "SessionStart", group: agentPetGroup, entry: agentPetEntry))
        let promptHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(event: "UserPromptSubmit", group: agentPetGroup, entry: agentPetEntry))

        let onlyOtherTrusted = """
        [hooks.state."\(hooksPath):session_start:0:0"]
        trusted_hash = "sha256:aaa"
        """
        XCTAssertFalse(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: hooks, configTOML: onlyOtherTrusted, hooksPath: hooksPath))

        let allAgentPetTrusted = """
        [hooks.state."\(hooksPath):session_start:0:0"]
        trusted_hash = "sha256:aaa"

        [hooks.state."\(hooksPath):session_start:1:0"]
        trusted_hash = "\(sessionStartHash)"

        [hooks.state."\(hooksPath):user_prompt_submit:0:0"]
        trusted_hash = "\(promptHash)"
        """
        XCTAssertTrue(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: hooks, configTOML: allAgentPetTrusted, hooksPath: hooksPath))
    }

    func testTrustedDetectionRejectsStaleHashAfterCommandRewrite() throws {
        let hooksPath = "/Users/test/.codex/hooks.json"
        let oldEntry: [String: Any] = ["type": "command", "command": "\"/Old/AgentPet.app/Contents/MacOS/agentpet\" hook --agent codex"]
        let oldGroup: [String: Any] = ["hooks": [oldEntry]]
        let oldHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(event: "SessionStart", group: oldGroup, entry: oldEntry))

        // App moved and stale-path repair rewrote the command, while config.toml still has the old hash.
        let movedHooks: [String: Any] = [
            "hooks": [
                "SessionStart": [["hooks": [["type": "command", "command": "\"/Applications/AgentPet.app/Contents/MacOS/agentpet\" hook --agent codex"]]]]
            ]
        ]
        let staleConfig = """
        [hooks.state."\(hooksPath):session_start:0:0"]
        trusted_hash = "\(oldHash)"
        """
        XCTAssertFalse(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: movedHooks, configTOML: staleConfig, hooksPath: hooksPath))
    }

    func testTrustedDetectionIgnoresForeignCommandMentioningAgentPet() throws {
        let hooksPath = "/Users/test/.codex/hooks.json"
        let cmd = "\"/Applications/AgentPet.app/Contents/MacOS/agentpet\" hook --agent codex"
        let ourEntry: [String: Any] = ["type": "command", "command": cmd]
        let ourGroup: [String: Any] = ["hooks": [ourEntry]]
        let ourHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(event: "SessionStart", group: ourGroup, entry: ourEntry))

        // Untrusted foreign hook mentioning "agentpet hook" must not be treated as ours.
        let hooks: [String: Any] = [
            "hooks": [
                "SessionStart": [
                    ["hooks": [["type": "command", "command": "echo agentpet hook"]]],
                    ourGroup,
                ]
            ]
        ]
        let config = """
        [hooks.state."\(hooksPath):session_start:1:0"]
        trusted_hash = "\(ourHash)"
        """
        XCTAssertTrue(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: hooks, configTOML: config, hooksPath: hooksPath))

        // Foreign-only hooks file must not report AgentPet hooks as trusted.
        let foreignOnly: [String: Any] = [
            "hooks": [
                "SessionStart": [["hooks": [["type": "command", "command": "echo agentpet hook"]]]]
            ]
        ]
        let foreignHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(
            event: "SessionStart",
            group: ["hooks": [["type": "command", "command": "echo agentpet hook"]]],
            entry: ["type": "command", "command": "echo agentpet hook"]
        ))
        let foreignConfig = """
        [hooks.state."\(hooksPath):session_start:0:0"]
        trusted_hash = "\(foreignHash)"
        """
        XCTAssertFalse(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: foreignOnly, configTOML: foreignConfig, hooksPath: hooksPath))
    }

    func testTrustedDetectionReturnsFalseWhenDisabledOrPartiallyTrusted() throws {
        let hooksPath = "/Users/test/.codex/hooks.json"
        let entry: [String: Any] = ["type": "command", "command": "agentpet hook --agent codex"]
        let group: [String: Any] = ["hooks": [entry]]
        let hooks: [String: Any] = [
            "hooks": [
                "SessionStart": [group],
                "Stop": [group],
            ]
        ]
        let startHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(event: "SessionStart", group: group, entry: entry))
        let stopHash = try XCTUnwrap(CodexHookConfig.expectedHookHash(event: "Stop", group: group, entry: entry))

        let partial = """
        [hooks.state."\(hooksPath):session_start:0:0"]
        trusted_hash = "\(startHash)"
        [hooks.state."\(hooksPath):stop:0:0"] # trailing comment
        trusted_hash = "" # empty hash does not count
        """
        XCTAssertFalse(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: hooks, configTOML: partial, hooksPath: hooksPath))

        let disabled = """
        [hooks.state."\(hooksPath):session_start:0:0"]
        trusted_hash = "\(startHash)"
        [hooks.state."\(hooksPath):stop:0:0"]
        enabled = false
        trusted_hash = "\(stopHash)"
        """
        XCTAssertFalse(CodexHookConfig.areAgentPetHooksTrusted(hooksJSON: hooks, configTOML: disabled, hooksPath: hooksPath))
    }
}
