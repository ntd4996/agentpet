import Foundation

/// One multiple-choice question from Claude Code's `AskUserQuestion` tool.
public struct PermissionQuestion: Codable, Sendable, Equatable {
    public struct Option: Codable, Sendable, Equatable {
        public let label: String
        public let description: String

        public init(label: String, description: String = "") {
            self.label = label
            self.description = description
        }
    }

    public let question: String
    public let header: String
    public let options: [Option]
    public let multiSelect: Bool

    public init(question: String, header: String = "", options: [Option], multiSelect: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }
}

/// A Claude Code `PermissionRequest` the pet may answer. Lives in the hook
/// process, which keeps the original tool input: the app only sends back a
/// decision, and anything short of a valid one produces no output, leaving the
/// prompt in the terminal untouched.
public struct PermissionPrompt {
    /// Tools the pet can answer for. Everything else stays in the terminal.
    public static let supportedTools: Set<String> = ["Bash", "PowerShell", "Edit", "Write", "AskUserQuestion"]
    static let maxDetailLength = 20_000

    public let sessionId: String
    public let toolName: String
    /// What the user is approving, in full. Empty for questions.
    public let detail: String
    public let questions: [PermissionQuestion]
    private let toolInput: [String: Any]

    /// `nil` when the payload isn't a permission request the pet can fully show.
    public init?(stdin: Data, gatedTools: Set<String> = ApprovalGateConfig.gatedTools()) {
        guard let payload = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any],
              payload["hook_event_name"] as? String == "PermissionRequest",
              let sessionId = payload["session_id"] as? String, !sessionId.isEmpty,
              let tool = payload["tool_name"] as? String,
              Self.supportedTools.contains(tool), gatedTools.contains(tool),
              let input = payload["tool_input"] as? [String: Any] else { return nil }
        if tool == "AskUserQuestion" {
            guard let questions = Self.questions(from: input) else { return nil }
            self.questions = questions
            detail = ""
        } else {
            guard let detail = Self.detail(tool: tool, input: input) else { return nil }
            self.detail = detail
            questions = []
        }
        self.sessionId = sessionId
        toolName = tool
        toolInput = input
    }

    // MARK: - What the user sees

    static func detail(tool: String, input: [String: Any]) -> String? {
        let text: String
        switch tool {
        case "Bash", "PowerShell":
            guard let command = input["command"] as? String, !command.isEmpty else { return nil }
            let unsandboxed = input["dangerouslyDisableSandbox"] as? Bool == true
            let background = input["run_in_background"] as? Bool == true
            text = (unsandboxed ? "[outside the sandbox]\n" : "") + (background ? "[in the background]\n" : "") + command
        case "Edit":
            guard let path = input["file_path"] as? String, !path.isEmpty,
                  let old = input["old_string"] as? String,
                  let new = input["new_string"] as? String else { return nil }
            var lines = [path]
            if input["replace_all"] as? Bool == true { lines.append("[replace all]") }
            lines += prefixed(old, "- ") + prefixed(new, "+ ")
            text = lines.joined(separator: "\n")
        case "Write":
            guard let path = input["file_path"] as? String, !path.isEmpty,
                  let content = input["content"] as? String else { return nil }
            text = path + "\n" + content
        default:
            return nil
        }
        let shown = visible(text)
        return shown.unicodeScalars.count <= maxDetailLength ? shown : nil
    }

    private static func prefixed(_ text: String, _ prefix: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return text.components(separatedBy: "\n").map { prefix + $0 }
    }

    /// Spells out characters that would hide or reorder part of the text, so
    /// what is on screen is what will run.
    public static func visible(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isHidden(scalar) {
                out.append(contentsOf: String(format: "<U+%04X>", scalar.value).unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func isHidden(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A: return false
        case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029: return true
        // Unicode Default_Ignorable_Code_Point, except U+FE0F (emoji style).
        case 0xAD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F,
             0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0E,
             0xFEFF, 0xFFA0, 0xFFF0...0xFFF8, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A,
             0xE0000...0xE0FFF: return true
        default: return false
        }
    }

    /// Short single-line details can be approved at a glance; anything else
    /// must be opened in full first.
    public static func fitsInRow(_ detail: String) -> Bool {
        detail.unicodeScalars.count <= 80 && !detail.contains("\n")
    }

    // MARK: - Questions

    static func questions(from input: [String: Any]) -> [PermissionQuestion]? {
        guard let raw = input["questions"] as? [[String: Any]], (1...4).contains(raw.count) else { return nil }
        var questions: [PermissionQuestion] = []
        var length = 0
        for item in raw {
            guard let text = item["question"] as? String, !text.isEmpty,
                  let rawOptions = item["options"] as? [[String: Any]], !rawOptions.isEmpty else { return nil }
            var options: [PermissionQuestion.Option] = []
            for option in rawOptions {
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                options.append(.init(label: label, description: option["description"] as? String ?? ""))
            }
            guard Set(options.map(\.label)).count == options.count else { return nil }
            length += text.count + options.reduce(0) { $0 + $1.label.count + $1.description.count }
            questions.append(PermissionQuestion(
                question: text, header: item["header"] as? String ?? "",
                options: options, multiSelect: item["multiSelect"] as? Bool ?? false))
        }
        guard Set(questions.map(\.question)).count == questions.count, length <= maxDetailLength else { return nil }
        return questions
    }

    /// `answers` in the shape Claude Code expects, or `nil` unless they cover
    /// exactly the questions asked with options that were offered.
    private func validated(_ answers: [String: [String]]) -> [String: String]? {
        guard !questions.isEmpty, answers.count == questions.count else { return nil }
        var result: [String: String] = [:]
        for question in questions {
            guard let labels = answers[question.question], !labels.isEmpty,
                  question.multiSelect || labels.count == 1,
                  Set(labels).count == labels.count,
                  Set(labels).isSubset(of: Set(question.options.map(\.label))) else { return nil }
            result[question.question] = labels.joined(separator: ", ")
        }
        return result
    }

    // MARK: - Hook output

    /// The JSON to print for `reply`, or `nil` to print nothing (no decision).
    public func hookOutput(for reply: ApprovalReply) -> String? {
        var decision: [String: Any]
        switch reply.decision {
        case .undecided:
            return nil
        case .deny:
            decision = ["behavior": "deny", "message": "The user denied this from AgentPet."]
        case .allow:
            decision = ["behavior": "allow"]
            if toolName == "AskUserQuestion" {
                guard let answers = validated(reply.answers ?? [:]) else { return nil }
                var input = toolInput
                input["answers"] = answers
                decision["updatedInput"] = input
            }
        }
        let output: [String: Any] = [
            "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
