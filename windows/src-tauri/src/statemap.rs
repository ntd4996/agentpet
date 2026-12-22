//! Maps an agent-native hook event name to a normalised pet state.
//! Ported from the macOS app's `StateMapper`. Returns `None` for events that
//! should not change state (ignored rather than treated as an error).

pub fn state(kind: &str, event: &str) -> Option<&'static str> {
    // Generic: a caller can pass a normalised state name directly.
    match event {
        "working" | "waiting" | "done" | "registered" | "idle" => {
            return Some(match event {
                "working" => "working",
                "waiting" => "waiting",
                "done" => "done",
                "registered" => "registered",
                _ => "idle",
            })
        }
        _ => {}
    }

    match kind {
        "claude" => match event {
            "SessionStart" => Some("registered"),
            "UserPromptSubmit" | "PreToolUse" | "PostToolUse" => Some("working"),
            "Notification" => Some("waiting"),
            "Stop" => Some("done"),
            _ => None, // SubagentStop etc. -> no change
        },
        "codex" => match event {
            "SessionStart" => Some("registered"),
            "UserPromptSubmit" | "PreToolUse" | "PostToolUse" | "SubagentStart" => Some("working"),
            "PermissionRequest" => Some("waiting"),
            "Stop" => Some("done"),
            // SubagentStop fires when a subagent finishes mid-session, not when
            // the main session is done; ignore it like Claude and Droid.
            "SubagentStop" => None,
            // A user interrupt aborts the turn without a Stop, which would leave
            // the session "running" until the stale timeout (issue #95).
            "Interrupt" => Some("idle"),
            _ => None,
        },
        // Factory Droid CLI: same Claude-nested payload; Notification is a
        // permission/approval request or 60s idle, mapped to "waiting".
        "droid" => match event {
            "SessionStart" => Some("registered"),
            "UserPromptSubmit" | "PreToolUse" | "PostToolUse" => Some("working"),
            "Notification" => Some("waiting"),
            "Stop" => Some("done"),
            _ => None, // SubagentStop etc. -> no change
        },
        "gemini" => match event {
            "SessionStart" => Some("registered"),
            "BeforeAgent" | "BeforeModel" | "BeforeTool" | "AfterTool" | "BeforeToolSelection"
            | "AfterModel" => Some("working"),
            "Notification" => Some("waiting"),
            "AfterAgent" | "SessionEnd" => Some("done"),
            _ => None,
        },
        "cursor" => match event {
            "sessionStart" => Some("registered"),
            "beforeSubmitPrompt" | "preToolUse" | "beforeShellExecution" => Some("working"),
            "stop" | "sessionEnd" => Some("done"),
            // subagentStop fires when a subagent finishes mid-session, not when
            // the main session is done; ignore it like Claude and Droid.
            "subagentStop" => None,
            _ => None,
        },
        "copilot" => match event {
            "SessionStart" => Some("registered"),
            "UserPromptSubmit" | "UserPromptSubmitted" | "PostToolUse" | "PreToolUse" => {
                Some("working")
            }
            "Notification" | "PermissionRequest" => Some("waiting"),
            "Stop" | "AgentStop" | "SessionEnd" => Some("done"),
            _ => None,
        },
        "opencode" => match event {
            // The JS plugin sends normalised states directly (handled at the top);
            // these map the raw opencode event names as a fallback.
            "session.created" => Some("working"),
            "session.idle" => Some("done"),
            _ => None,
        },
        "windsurf" => match event {
            "pre_user_prompt" => Some("working"),
            "post_cascade_response" | "post_cascade_response_with_transcript" => Some("done"),
            _ => None,
        },
        "antigravity" => match event {
            "PreInvocation" | "PreToolUse" | "PostToolUse" | "PostInvocation" => Some("working"),
            "Stop" => Some("done"),
            _ => None,
        },
        "kiro" => match event {
            "agentSpawn" | "AgentSpawn" => Some("registered"),
            "userPromptSubmit" | "UserPromptSubmit" | "preToolUse" | "PreToolUse"
            | "postToolUse" | "PostToolUse" => Some("working"),
            "notification" | "Notification" => Some("waiting"),
            "stop" | "Stop" => Some("done"),
            _ => None,
        },
        // xAI Grok Build sends snake_case event VALUES in its payload.
        "grok" => match event {
            "session_start" => Some("registered"),
            "user_prompt_submit" | "pre_tool_use" | "post_tool_use" => Some("working"),
            "notification" => Some("waiting"),
            "stop" => Some("done"),
            _ => None,
        },
        // jcode observer hooks (port of the macOS StateMapper). post_tool doubles
        // as a heartbeat so a long turn isn't pruned as stale. A turn ending on a
        // question arrives pre-normalised as "waiting" (handled at the top).
        "jcode" => match event {
            "session_start" => Some("registered"),
            "turn_start" | "post_tool" => Some("working"),
            "turn_end" => Some("done"),
            _ => None,
        },
        _ => None,
    }
}

/// True when an event means the whole session ended (remove it, don't linger).
pub fn is_session_end(kind: &str, event: &str) -> bool {
    matches!(
        (kind, event),
        ("claude", "SessionEnd") | ("gemini", "SessionEnd") | ("cursor", "sessionEnd") | ("droid", "SessionEnd") | ("codex", "SessionEnd")
            | ("grok", "session_end") | ("jcode", "session_end")
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_interrupt_is_idle_and_stop_stays_done() {
        assert_eq!(state("codex", "Interrupt"), Some("idle"));
        assert_eq!(state("codex", "Stop"), Some("done"));
    }

    #[test]
    fn codex_session_end_ends_the_session() {
        assert!(is_session_end("codex", "SessionEnd"));
        assert!(!is_session_end("codex", "Stop"));
    }

    #[test]
    fn codex_subagent_stop_is_ignored() {
        assert_eq!(state("codex", "SubagentStop"), None);
        assert_eq!(state("codex", "Stop"), Some("done"));
    }

    #[test]
    fn cursor_subagent_stop_is_ignored_and_stop_stays_done() {
        assert_eq!(state("cursor", "subagentStop"), None);
        assert_eq!(state("cursor", "stop"), Some("done"));
        assert!(is_session_end("cursor", "sessionEnd"));
    }
}
