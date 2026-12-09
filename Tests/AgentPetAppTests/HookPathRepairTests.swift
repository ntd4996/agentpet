import XCTest
@testable import AgentPetCore
@testable import agentpet

@MainActor
final class HookPathRepairTests: XCTestCase {
    private let currentPath = "/Applications/AgentPet.app/Contents/MacOS/agentpet"
    private let foreign = "echo agentpet hook"

    private func withSettings(command: String, _ check: (AgentHookSpec) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("settings.json").path
        let spec = AgentHookSpec(kind: .claude, style: .claudeNested, events: ["Stop"], settingsPath: path)
        let settings: [String: Any] = ["hooks": ["Stop": [["matcher": "Bash", "hooks": [
            ["command": command], ["command": foreign, "timeout": 42],
        ]]]], "unrelated": true]
        try HookInstaller.writeSettings(settings, path: path)
        try check(spec)
    }

    func testCurrentHookBesideMisleadingForeignCommandDoesNotRewrite() throws {
        try withSettings(command: "\"\(currentPath)\" hook --agent claude") { spec in
            let url = URL(fileURLWithPath: spec.settingsPath)
            let original = try Data(contentsOf: url)
            let timestamp = Date(timeIntervalSince1970: 1_000)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: spec.settingsPath)
            for _ in 0..<2 {
                SettingsModel.repairStaleHookPathsIfNeeded(spec: spec, currentPath: currentPath)
                XCTAssertEqual(try Data(contentsOf: url), original)
                let attributes = try FileManager.default.attributesOfItem(atPath: spec.settingsPath)
                XCTAssertEqual(attributes[.modificationDate] as? Date, timestamp, "Launch must not rewrite up-to-date hooks")
            }
        }
    }

    func testStaleOwnedHookIsRepairedAndForeignCommandPreserved() throws {
        let stale = "\"/old/AgentPet.app/Contents/MacOS/agentpet\" hook --agent claude"
        try withSettings(command: stale) { spec in
            SettingsModel.repairStaleHookPathsIfNeeded(spec: spec, currentPath: currentPath)
            let settings = try HookInstaller.readSettings(path: spec.settingsPath)
            let groups = try XCTUnwrap((settings["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
            let commands = groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
            XCTAssertEqual(commands, [foreign, "\"\(currentPath)\" hook --agent claude"])
            XCTAssertFalse(commands.contains(stale))
            XCTAssertEqual(groups.first?["matcher"] as? String, "Bash")
            XCTAssertEqual((groups.first?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int, 42)
            XCTAssertEqual(settings["unrelated"] as? Bool, true)
            XCTAssertTrue(HookInstaller.isInstalledOnDisk(path: spec.settingsPath, events: spec.events, style: spec.style))
            let repaired = try Data(contentsOf: URL(fileURLWithPath: spec.settingsPath))
            SettingsModel.repairStaleHookPathsIfNeeded(spec: spec, currentPath: currentPath)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: spec.settingsPath)), repaired)
        }
    }

    func testForeignOnlyHookIsNotRepairedOrInstalled() throws {
        try withSettings(command: foreign) { spec in
            let url = URL(fileURLWithPath: spec.settingsPath)
            let original = try Data(contentsOf: url)
            SettingsModel.repairStaleHookPathsIfNeeded(spec: spec, currentPath: currentPath)
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertFalse(HookInstaller.isInstalledOnDisk(path: spec.settingsPath, events: spec.events, style: spec.style))
        }
    }
}
