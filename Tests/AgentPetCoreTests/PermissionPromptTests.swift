import XCTest
@testable import AgentPetCore

final class PermissionPromptTests: XCTestCase {
    private func prompt(
        _ tool: String, _ input: [String: Any], event: String = "PermissionRequest",
        gated: Set<String> = PermissionPrompt.supportedTools
    ) -> PermissionPrompt? {
        let payload: [String: Any] = [
            "session_id": "s", "cwd": "/p", "hook_event_name": event, "tool_name": tool, "tool_input": input,
        ]
        return PermissionPrompt(stdin: try! JSONSerialization.data(withJSONObject: payload), gatedTools: gated)
    }

    private func decision(_ output: String?) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(XCTUnwrap(output).utf8)) as? [String: Any]
        let specific = try XCTUnwrap(object?["hookSpecificOutput"] as? [String: Any])
        XCTAssertEqual(specific["hookEventName"] as? String, "PermissionRequest")
        return try XCTUnwrap(specific["decision"] as? [String: Any])
    }

    // MARK: - Which requests reach the pet

    func testOnlyGatedSupportedPermissionRequestsAreShown() {
        XCTAssertNotNil(prompt("Bash", ["command": "ls"]))
        XCTAssertNil(prompt("Bash", ["command": "ls"], event: "PreToolUse"))
        XCTAssertNil(prompt("Bash", ["command": "ls"], gated: []))
        XCTAssertNil(prompt("Write", ["file_path": "/a", "content": "x"], gated: ["Bash"]))
        XCTAssertNil(prompt("WebFetch", ["url": "https://x"], gated: ["WebFetch"]))
        XCTAssertNil(PermissionPrompt(stdin: Data("not json".utf8), gatedTools: ["Bash"]))
    }

    func testRequestsThatCannotBeShownInFullStayInTheTerminal() {
        XCTAssertNil(prompt("Bash", [:]))
        XCTAssertNil(prompt("Bash", ["command": ""]))
        XCTAssertNil(prompt("Bash", ["command": ["ls"]]))
        XCTAssertNil(prompt("Edit", ["file_path": "/a", "old_string": "x"]))
        XCTAssertNil(prompt("Write", ["file_path": "/a"]))
        XCTAssertNil(prompt("Bash", ["command": String(repeating: "a", count: 20_001)]))
        XCTAssertNotNil(prompt("Bash", ["command": String(repeating: "a", count: 20_000)]))
    }

    // MARK: - What the user sees

    func testDetailShowsTheCommandNotItsDescription() {
        let shown = prompt("Bash", ["command": "rm -rf build", "description": "List files"])
        XCTAssertEqual(shown?.detail, "rm -rf build")
        let unsandboxed = prompt("Bash", ["command": "ls", "dangerouslyDisableSandbox": true])
        XCTAssertEqual(unsandboxed?.detail, "[outside the sandbox]\nls")
        XCTAssertEqual(prompt("Bash", ["command": "ls", "run_in_background": true])?.detail, "[in the background]\nls")
    }

    func testEditAndWriteDetails() {
        let edit = prompt("Edit", ["file_path": "/a", "old_string": "x\ny", "new_string": "z", "replace_all": true])
        XCTAssertEqual(edit?.detail, "/a\n[replace all]\n- x\n- y\n+ z")
        XCTAssertEqual(prompt("Write", ["file_path": "/a", "content": "hi"])?.detail, "/a\nhi")
    }

    func testHiddenCharactersAreSpelledOut() {
        XCTAssertEqual(PermissionPrompt.visible("a\u{202E}b\u{200B}c\rd\u{1B}\te\nf"), "a<U+202E>b<U+200B>c<U+000D>d<U+001B>\te\nf")
        XCTAssertEqual(PermissionPrompt.visible("a\u{E0041}\u{AD}\u{3164}\u{2063}"), "a<U+E0041><U+00AD><U+3164><U+2063>")
        XCTAssertEqual(PermissionPrompt.visible("❤\u{FE0F}"), "❤\u{FE0F}")
        XCTAssertEqual(PermissionPrompt.visible("xin chào 你好"), "xin chào 你好")
    }

    func testOnlyShortSingleLineDetailsFitInTheRow() {
        XCTAssertTrue(PermissionPrompt.fitsInRow(String(repeating: "a", count: 80)))
        XCTAssertFalse(PermissionPrompt.fitsInRow(String(repeating: "a", count: 81)))
        XCTAssertFalse(PermissionPrompt.fitsInRow("a" + String(repeating: "\u{0301}", count: 100)))
        XCTAssertFalse(PermissionPrompt.fitsInRow("ls\nrm -rf /"))
    }

    // MARK: - Output

    func testAllowDenyAndNoDecision() throws {
        let bash = try XCTUnwrap(prompt("Bash", ["command": "ls"]))
        let allow = try decision(bash.hookOutput(for: ApprovalReply(.allow)))
        XCTAssertEqual(allow["behavior"] as? String, "allow")
        XCTAssertNil(allow["updatedInput"])
        XCTAssertEqual(try decision(bash.hookOutput(for: ApprovalReply(.deny)))["behavior"] as? String, "deny")
        XCTAssertNil(bash.hookOutput(for: ApprovalReply(.undecided)))
    }

    private let color: [String: Any] = [
        "question": "Color?", "header": "C",
        "options": [["label": "Red", "description": "r"], ["label": "Blue"]], "multiSelect": false,
    ]
    private let sizes: [String: Any] = [
        "question": "Sizes?", "options": [["label": "S"], ["label": "M"], ["label": "L"]], "multiSelect": true,
    ]

    func testAnswersAreAddedToTheOriginalInput() throws {
        let ask = try XCTUnwrap(prompt("AskUserQuestion", ["questions": [color, sizes], "extra": "kept"]))
        let reply = ApprovalReply(.allow, answers: ["Color?": ["Blue"], "Sizes?": ["S", "L"]])
        let result = try decision(ask.hookOutput(for: reply))
        let input = try XCTUnwrap(result["updatedInput"] as? [String: Any])
        XCTAssertEqual(input["answers"] as? [String: String], ["Color?": "Blue", "Sizes?": "S, L"])
        XCTAssertEqual(input["extra"] as? String, "kept")
        XCTAssertEqual((input["questions"] as? [[String: Any]])?.count, 2)
    }

    func testAnswersThatDoNotMatchTheQuestionsProduceNoOutput() throws {
        let ask = try XCTUnwrap(prompt("AskUserQuestion", ["questions": [color, sizes]]))
        let bad: [[String: [String]]?] = [
            nil, [:],
            ["Color?": ["Blue"]],
            ["Color?": ["Green"], "Sizes?": ["S"]],
            ["Color?": ["Red", "Blue"], "Sizes?": ["S"]],
            ["Color?": ["Red"], "Sizes?": []],
            ["Color?": ["Red"], "Sizes?": ["S", "S"]],
            ["Color?": ["Red"], "Other?": ["S"]],
            ["Color?": ["Red"], "Sizes?": ["S"], "Other?": ["S"]],
        ]
        for answers in bad {
            XCTAssertNil(ask.hookOutput(for: ApprovalReply(.allow, answers: answers)), "\(String(describing: answers))")
        }
    }

    func testMalformedQuestionsStayInTheTerminal() {
        XCTAssertNil(prompt("AskUserQuestion", [:]))
        XCTAssertNil(prompt("AskUserQuestion", ["questions": []]))
        XCTAssertNil(prompt("AskUserQuestion", ["questions": [color, color]]))
        XCTAssertNil(prompt("AskUserQuestion", ["questions": [["question": "Q", "options": []]]]))
        XCTAssertNil(prompt("AskUserQuestion", ["questions": [["question": "Q", "options": [["label": "A"], ["label": "A"]]]]]))
        XCTAssertNil(prompt("AskUserQuestion", ["questions": Array(repeating: color, count: 5)]))
    }
}
