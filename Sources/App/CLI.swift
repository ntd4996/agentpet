import AgentPetCore
import Foundation

/// CLI helper invoked by agent hooks: `agentpet hook --event ... --session ...`.
enum HookCLI {
    static func run(arguments: [String]) -> Never {
        // Explicit flags win (used by opencode's plugin and the run wrapper);
        // otherwise fall back to the agent's hook payload on stdin, decoded with
        // that agent's field convention. `--agent` selects the agent.
        let now = Date()
        let parsed = HookArguments.parse(arguments)
        let kind = parsed.agent.flatMap(AgentKind.init(rawValue:)) ?? .claude
        let flagged = parsed.makeEvent(now: now)
        // Read once: a permission request needs the raw payload again below.
        let stdin = flagged == nil && kind != .jcode ? FileHandle.standardInput.readDataToEndOfFile() : Data()
        // jcode describes the event in JCODE_HOOK_* env vars, not on stdin.
        var event = flagged
            ?? (kind == .jcode
                ? JcodeHookPayload.event(env: ProcessInfo.processInfo.environment, now: now)
                : HookPayload.event(forAgent: kind, stdin: stdin, now: now))

        // Tag the event with the terminal we're running in, so a click on the
        // session's bubble row can focus that exact window/tab later.
        let terminal = TerminalInfo.capture()
        event?.terminalProgram = terminal.program
        event?.terminalTTY = terminal.tty
        event?.terminalFocusURL = terminal.focusURL

        guard let event else {
            FileHandle.standardError.write(Data(
                "usage: agentpet hook --event <name> --session <id> [--project <path>] [--agent <kind>] [--message <text>]\n         or pipe a Claude Code hook JSON payload on stdin\n".utf8
            ))
            // Fail OPEN: a monitoring hook must never block the agent. Some agents
            // (e.g. Grok Build) scan ~/.claude / ~/.cursor and feed us a payload we
            // can't decode; exit 2 there would be read as a Stop-gate "keep going"
            // (re-prompt loop) or a PreToolUse "deny". Exit 0 = do nothing, safely.
            exit(0)
        }
        // Claude Code is showing a permission prompt. If the pet may answer it,
        // wait for a click; its terminal prompt stays usable meanwhile. Printing
        // nothing means "no decision", so every failure leaves it to the terminal.
        if (parsed.agent ?? AgentKind.claude.rawValue) == AgentKind.claude.rawValue,
           event.eventName == "PermissionRequest" {
            guard let prompt = PermissionPrompt(stdin: stdin) else { exit(0) }
            var request = event
            request.approvalRequestId = UUID().uuidString
            request.toolName = prompt.toolName
            request.toolDetail = prompt.detail
            request.toolQuestions = prompt.questions
            let reply = EventSender.sendAndAwaitReply(request, socketPath: AgentPetPaths.socketPath)
            if let output = prompt.hookOutput(for: reply) { print(output) }
            exit(0)
        }
        EventSender.send(event, socketPath: AgentPetPaths.socketPath, queueDir: AgentPetPaths.queueDir)
        exit(0)
    }
}
