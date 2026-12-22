import XCTest
@testable import AgentPetCore

final class ClaudeHookPayloadTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 100)

    private func payload(_ json: String) -> ClaudeHookPayload? {
        ClaudeHookPayload.decode(from: Data(json.utf8))
    }

    func testDecodesSessionStart() {
        let event = payload(#"{"session_id":"abc","cwd":"/Users/x/proj","hook_event_name":"SessionStart"}"#)?
            .makeEvent(now: now)
        XCTAssertEqual(event?.sessionId, "abc")
        XCTAssertEqual(event?.project, "/Users/x/proj")
        XCTAssertEqual(event?.eventName, "SessionStart")
        XCTAssertEqual(event?.agentKind, .claude)
    }

    func testDecodesNotificationWithMessage() {
        let p = payload(#"{"session_id":"s","cwd":"/p","hook_event_name":"Notification","message":"needs permission"}"#)
        let event = p?.makeEvent(now: now)
        XCTAssertEqual(event?.message, "needs permission")
        XCTAssertEqual(StateMapper.state(for: .claude, eventName: event!.eventName), .waiting)
    }

    func testIgnoresUnknownFields() {
        // Real Claude payloads carry extra keys (transcript_path, stop_hook_active, ...).
        let event = payload(#"{"session_id":"s","hook_event_name":"Stop","transcript_path":"/t","stop_hook_active":false}"#)?
            .makeEvent(now: now)
        XCTAssertEqual(event?.eventName, "Stop")
        XCTAssertNil(event?.project)
    }

    func testNilWhenMissingEssentialFields() {
        XCTAssertNil(payload(#"{"cwd":"/p"}"#)?.makeEvent(now: now))
        XCTAssertNil(payload("not json"))
    }

    // MARK: - model field

    func testDecodesModelDisplayName() {
        let json = #"{"session_id":"s","hook_event_name":"Stop","model":{"id":"claude-sonnet-4-6-20250514","display_name":"Sonnet 4.6"}}"#
        let event = payload(json)?.makeEvent(now: now)
        XCTAssertEqual(event?.model, "Sonnet 4.6")
    }

    func testFallsBackToModelIdWhenNoDisplayName() {
        let json = #"{"session_id":"s","hook_event_name":"Stop","model":{"id":"gpt-5.1"}}"#
        let event = payload(json)?.makeEvent(now: now)
        XCTAssertEqual(event?.model, "gpt-5.1")
    }

    func testDecodesBareStringModel() {
        let json = #"{"session_id":"s","hook_event_name":"Stop","model":"some-model"}"#
        let event = payload(json)?.makeEvent(now: now)
        XCTAssertEqual(event?.model, "some-model")
    }

    func testNilModelWhenAbsent() {
        let json = #"{"session_id":"s","hook_event_name":"Stop"}"#
        let event = payload(json)?.makeEvent(now: now)
        XCTAssertNil(event?.model)
    }

    func testMalformedModelDoesNotBreakDecode() {
        // model is a number, not an object/string — must not fail the whole payload.
        let json = #"{"session_id":"s","hook_event_name":"Stop","model":123}"#
        let event = payload(json)?.makeEvent(now: now)
        XCTAssertEqual(event?.eventName, "Stop", "payload must still decode")
        XCTAssertNil(event?.model)
    }

    // MARK: - Other agents routed through ClaudeHookPayload (claudeNested style)

    func testCodexPreToolUseActivityMessage() {
        let json = #"{"session_id":"cx1","cwd":"/proj","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"npm test"}}"#
        let event = payload(json)?.makeEvent(now: now, kind: .codex)
        XCTAssertEqual(event?.agentKind, .codex)
        XCTAssertTrue(ActivityTheme.chef.running.contains(event?.message ?? ""), "got \(event?.message ?? "nil")")
    }

    func testGeminiBeforeToolActivityMessage() {
        let json = #"{"session_id":"gm1","cwd":"/proj","hook_event_name":"BeforeTool","tool_name":"run_shell_command","tool_input":{"command":"ls"}}"#
        let event = payload(json)?.makeEvent(now: now, kind: .gemini)
        XCTAssertEqual(event?.agentKind, .gemini)
        XCTAssertTrue(ActivityTheme.chef.running.contains(event?.message ?? ""), "got \(event?.message ?? "nil")")
    }
}

// MARK: - ApprovalGateConfig (opt-in whitelist file)

final class ApprovalGateConfigTests: XCTestCase {
    func testMissingConfigMeansGateOff() {
        let missing = NSTemporaryDirectory() + "agentpet-missing-\(UUID().uuidString).json"
        XCTAssertEqual(ApprovalGateConfig.gatedTools(path: missing), [])
    }

    func testValidConfigEnablesListedTools() throws {
        let path = NSTemporaryDirectory() + "agentpet-gate-\(UUID().uuidString).json"
        try #"{"tools":["Bash","Write"]}"#.write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertEqual(ApprovalGateConfig.gatedTools(path: path), ["Bash", "Write"])
    }

    func testMalformedConfigMeansGateOff() throws {
        let path = NSTemporaryDirectory() + "agentpet-gate-\(UUID().uuidString).json"
        try "not json".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertEqual(ApprovalGateConfig.gatedTools(path: path), [])
    }

    func testSetEnabledWritesFileAndIsEnabledReadsIt() {
        let path = NSTemporaryDirectory() + "agentpet-gate-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: path) }
        ApprovalGateConfig.setEnabled(true, path: path)
        XCTAssertTrue(ApprovalGateConfig.isEnabled(path: path))
        XCTAssertEqual(ApprovalGateConfig.gatedTools(path: path), PermissionPrompt.supportedTools)
    }

    func testSetEnabledFalseRemovesFile() {
        let path = NSTemporaryDirectory() + "agentpet-gate-\(UUID().uuidString).json"
        ApprovalGateConfig.setEnabled(true, path: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        ApprovalGateConfig.setEnabled(false, path: path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(ApprovalGateConfig.isEnabled(path: path))
    }

    func testOnlyUnsupportedToolsCountsAsOff() throws {
        let path = NSTemporaryDirectory() + "agentpet-gate-\(UUID().uuidString).json"
        try #"{"tools":["WebFetch"]}"#.write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertFalse(ApprovalGateConfig.isEnabled(path: path))
    }
}
