//! Claude Code permission prompts the pet may answer (opt-in). Mirrors the macOS
//! PermissionPrompt: the hook process keeps the original tool input, the app
//! only sends back a decision, and anything short of a valid one prints nothing,
//! which leaves the prompt in the terminal untouched.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

/// Tools the pet can answer for. Everything else stays in the terminal.
pub const SUPPORTED_TOOLS: [&str; 5] = ["AskUserQuestion", "Bash", "Edit", "PowerShell", "Write"];
const MAX_DETAIL: usize = 20_000;

pub struct Prompt {
    pub tool: String,
    /// What the user is approving, in full. Empty for questions.
    pub detail: String,
    /// `{question, header, options: [{label, description}], multiSelect}` items.
    pub questions: Vec<Value>,
    input: Map<String, Value>,
}

// ----- opt-in config --------------------------------------------------------

fn base_dir() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".agentpet"))
}

fn gated_tools_at(path: &Path) -> HashSet<String> {
    let Ok(data) = std::fs::read_to_string(path) else { return HashSet::new() };
    let Ok(v) = serde_json::from_str::<Value>(&data) else { return HashSet::new() };
    v.get("tools")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).filter(|t| SUPPORTED_TOOLS.contains(t)).map(String::from).collect())
        .unwrap_or_default()
}

/// Tools turned on in `~/.agentpet/approval-gate.json` (`{"tools": [...]}`, same
/// file as the macOS app). Missing or unreadable means the feature is off.
pub fn gated_tools() -> HashSet<String> {
    base_dir().map(|d| gated_tools_at(&d.join("approval-gate.json"))).unwrap_or_default()
}

pub fn set_enabled(on: bool) -> std::io::Result<()> {
    let dir = base_dir().ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "home directory not found"))?;
    let path = dir.join("approval-gate.json");
    if on {
        std::fs::create_dir_all(&dir)?;
        return std::fs::write(path, json!({ "tools": SUPPORTED_TOOLS }).to_string());
    }
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

// ----- signed replies --------------------------------------------------------
// Any local process could own our port while the app is closed, so a reply only
// counts when it is signed, over the hook's own nonce, with the key the app wrote
// to a private file. The key itself never goes over the wire.

fn token_path() -> Option<PathBuf> {
    base_dir().map(|d| d.join("gate-token"))
}

/// 32 random bytes as hex: the key, and each request's nonce.
pub fn random_hex() -> Option<String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).ok()?;
    Some(hex(&bytes))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn write_token_at(path: &Path) -> Option<String> {
    let token = random_hex()?;
    std::fs::create_dir_all(path.parent()?).ok()?;
    let tmp = path.with_extension(format!("tmp{}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
    let written = opts.open(&tmp).and_then(|mut f| std::io::Write::write_all(&mut f, token.as_bytes()));
    if written.and_then(|_| std::fs::rename(&tmp, path)).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return None;
    }
    Some(token)
}

fn app_token() -> &'static OnceLock<Option<String>> {
    static T: OnceLock<Option<String>> = OnceLock::new();
    &T
}

/// App side: call once the listener owns the port.
pub fn init_token() {
    app_token().get_or_init(|| token_path().and_then(|p| write_token_at(&p)));
}

fn sign(token: &str, nonce: &str, reply: &str) -> String {
    let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, token.as_bytes());
    hex(ring::hmac::sign(&key, format!("{nonce}\n{reply}").as_bytes()).as_ref())
}

/// App side: the signed reply body for a waiting hook.
pub fn reply_json(nonce: &str, decision: &str, answers: &HashMap<String, Vec<String>>) -> String {
    let reply = json!({ "decision": decision, "answers": answers }).to_string();
    match app_token().get().and_then(|t| t.as_deref()) {
        Some(token) => json!({ "reply": reply, "signature": sign(token, nonce, &reply) }).to_string(),
        None => String::new(),
    }
}

/// Hook side: the reply, only if the app signed it for this request.
pub fn verified_reply(body: &str, nonce: &str) -> Option<Value> {
    let token = std::fs::read_to_string(token_path()?).ok()?;
    check_reply(body, nonce, &token)
}

fn check_reply(body: &str, nonce: &str, token: &str) -> Option<Value> {
    let v: Value = serde_json::from_str(body).ok()?;
    let reply = v.get("reply")?.as_str()?;
    let valid = token.len() == 64 && v.get("signature")?.as_str()? == sign(token, nonce, reply);
    if valid { serde_json::from_str(reply).ok() } else { None }
}

// ----- what the user sees ---------------------------------------------------

impl Prompt {
    /// `None` when the payload isn't a permission request the pet can fully show.
    pub fn parse(payload: &Value, gated: &HashSet<String>) -> Option<Prompt> {
        if payload.get("hook_event_name")?.as_str()? != "PermissionRequest" {
            return None;
        }
        payload.get("session_id")?.as_str().filter(|s| !s.is_empty())?;
        let tool = payload.get("tool_name")?.as_str()?;
        if !SUPPORTED_TOOLS.contains(&tool) || !gated.contains(tool) {
            return None;
        }
        let input = payload.get("tool_input")?.as_object()?;
        let (detail, questions) = if tool == "AskUserQuestion" {
            (String::new(), questions(input)?)
        } else {
            (detail(tool, input)?, Vec::new())
        };
        Some(Prompt { tool: tool.into(), detail, questions, input: input.clone() })
    }

    /// The JSON to print for a verified reply, or `None` to print nothing.
    pub fn hook_output(&self, reply: &Value) -> Option<String> {
        let decision = match reply.get("decision")?.as_str()? {
            "deny" => json!({ "behavior": "deny", "message": "The user denied this from AgentPet." }),
            "allow" if self.tool == "AskUserQuestion" => {
                let mut input = self.input.clone();
                input.insert("answers".into(), Value::Object(self.validated(reply.get("answers")?)?));
                json!({ "behavior": "allow", "updatedInput": input })
            }
            "allow" => json!({ "behavior": "allow" }),
            _ => return None,
        };
        Some(json!({ "hookSpecificOutput": { "hookEventName": "PermissionRequest", "decision": decision } }).to_string())
    }

    /// Answers in the shape Claude Code expects, or `None` unless they cover
    /// exactly the questions asked with options that were offered.
    fn validated(&self, answers: &Value) -> Option<Map<String, Value>> {
        let answers = answers.as_object()?;
        if self.questions.is_empty() || answers.len() != self.questions.len() {
            return None;
        }
        let mut out = Map::new();
        for q in &self.questions {
            let text = q["question"].as_str()?;
            let labels: Vec<&str> = answers.get(text)?.as_array()?.iter().map(Value::as_str).collect::<Option<_>>()?;
            let offered: HashSet<&str> = q["options"].as_array()?.iter().filter_map(|o| o["label"].as_str()).collect();
            let unique: HashSet<&str> = labels.iter().copied().collect();
            if labels.is_empty()
                || (labels.len() > 1 && q["multiSelect"] != true)
                || unique.len() != labels.len()
                || !unique.is_subset(&offered)
            {
                return None;
            }
            out.insert(text.into(), json!(labels.join(", ")));
        }
        Some(out)
    }
}

fn detail(tool: &str, input: &Map<String, Value>) -> Option<String> {
    let text = |key: &str| input.get(key).and_then(Value::as_str);
    let flag = |key: &str| input.get(key) == Some(&Value::Bool(true));
    let shown = match tool {
        "Bash" | "PowerShell" => {
            let command = text("command").filter(|c| !c.is_empty())?;
            let sandbox = if flag("dangerouslyDisableSandbox") { "[outside the sandbox]\n" } else { "" };
            let background = if flag("run_in_background") { "[in the background]\n" } else { "" };
            format!("{sandbox}{background}{command}")
        }
        "Edit" => {
            let mut lines = vec![text("file_path").filter(|p| !p.is_empty())?.to_string()];
            let (old, new) = (text("old_string")?, text("new_string")?);
            if flag("replace_all") {
                lines.push("[replace all]".into());
            }
            for (body, prefix) in [(old, "- "), (new, "+ ")] {
                if !body.is_empty() {
                    lines.extend(body.split('\n').map(|l| format!("{prefix}{l}")));
                }
            }
            lines.join("\n")
        }
        "Write" => format!("{}\n{}", text("file_path").filter(|p| !p.is_empty())?, text("content")?),
        _ => return None,
    };
    let shown = visible(&shown);
    (shown.chars().count() <= MAX_DETAIL).then_some(shown)
}

/// Spells out characters that would hide or reorder part of the text, so what
/// is on screen is what will run.
fn visible(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        if is_hidden(c) {
            out.push_str(&format!("<U+{:04X}>", c as u32));
        } else {
            out.push(c);
        }
    }
    out
}

fn is_hidden(c: char) -> bool {
    match c as u32 {
        0x09 | 0x0A => false,
        0x00..=0x1F | 0x7F..=0x9F | 0x2028 | 0x2029 => true,
        // Unicode Default_Ignorable_Code_Point, except U+FE0F (emoji style).
        0xAD | 0x034F | 0x061C | 0x115F | 0x1160 | 0x17B4 | 0x17B5 | 0x180B..=0x180F
        | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x206F | 0x3164 | 0xFE00..=0xFE0E
        | 0xFEFF | 0xFFA0 | 0xFFF0..=0xFFF8 | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A
        | 0xE0000..=0xE0FFF => true,
        _ => false,
    }
}

fn questions(input: &Map<String, Value>) -> Option<Vec<Value>> {
    let raw = input.get("questions")?.as_array()?;
    if !(1..=4).contains(&raw.len()) {
        return None;
    }
    let (mut out, mut seen, mut length) = (Vec::new(), HashSet::new(), 0);
    for item in raw {
        let question = item.get("question")?.as_str().filter(|q| !q.is_empty())?;
        let raw_options = item.get("options")?.as_array()?;
        let (mut options, mut labels) = (Vec::new(), HashSet::new());
        for option in raw_options {
            let label = option.get("label")?.as_str().filter(|l| !l.is_empty())?;
            let description = option.get("description").and_then(Value::as_str).unwrap_or("");
            if !labels.insert(label) {
                return None;
            }
            length += label.chars().count() + description.chars().count();
            options.push(json!({ "label": label, "description": description }));
        }
        if options.is_empty() || !seen.insert(question) {
            return None;
        }
        length += question.chars().count();
        out.push(json!({
            "question": question,
            "options": options,
            "multiSelect": item.get("multiSelect") == Some(&Value::Bool(true)),
        }));
    }
    (length <= MAX_DETAIL).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn all() -> HashSet<String> {
        SUPPORTED_TOOLS.iter().map(|t| t.to_string()).collect()
    }

    fn payload(tool: &str, input: Value) -> Value {
        json!({ "session_id": "s", "hook_event_name": "PermissionRequest", "tool_name": tool, "tool_input": input })
    }

    fn prompt(tool: &str, input: Value) -> Option<Prompt> {
        Prompt::parse(&payload(tool, input), &all())
    }

    fn decision(out: Option<String>) -> Value {
        let v: Value = serde_json::from_str(&out.unwrap()).unwrap();
        assert_eq!(v["hookSpecificOutput"]["hookEventName"], "PermissionRequest");
        v["hookSpecificOutput"]["decision"].clone()
    }

    #[test]
    fn only_gated_supported_permission_requests_are_shown() {
        assert!(prompt("Bash", json!({ "command": "ls" })).is_some());
        assert!(prompt("WebFetch", json!({ "url": "x" })).is_none());
        assert!(Prompt::parse(&payload("Bash", json!({ "command": "ls" })), &HashSet::new()).is_none());
        let mut p = payload("Bash", json!({ "command": "ls" }));
        p["hook_event_name"] = json!("PreToolUse");
        assert!(Prompt::parse(&p, &all()).is_none());
        assert!(Prompt::parse(&Value::Null, &all()).is_none());
    }

    #[test]
    fn requests_that_cannot_be_shown_in_full_stay_in_the_terminal() {
        assert!(prompt("Bash", json!({})).is_none());
        assert!(prompt("Bash", json!({ "command": "" })).is_none());
        assert!(prompt("Bash", json!({ "command": ["ls"] })).is_none());
        assert!(prompt("Edit", json!({ "file_path": "/a", "old_string": "x" })).is_none());
        assert!(prompt("Write", json!({ "file_path": "/a" })).is_none());
        assert!(prompt("Bash", json!({ "command": "a".repeat(MAX_DETAIL + 1) })).is_none());
        assert!(prompt("Bash", json!({ "command": "a".repeat(MAX_DETAIL) })).is_some());
    }

    #[test]
    fn detail_shows_the_real_content() {
        let bash = prompt("Bash", json!({ "command": "rm -rf build", "description": "List files" })).unwrap();
        assert_eq!(bash.detail, "rm -rf build");
        let open = prompt("PowerShell", json!({ "command": "ls", "dangerouslyDisableSandbox": true })).unwrap();
        assert_eq!(open.detail, "[outside the sandbox]\nls");
        let edit = prompt("Edit", json!({ "file_path": "/a", "old_string": "x\ny", "new_string": "z", "replace_all": true })).unwrap();
        assert_eq!(edit.detail, "/a\n[replace all]\n- x\n- y\n+ z");
        assert_eq!(prompt("Write", json!({ "file_path": "/a", "content": "hi" })).unwrap().detail, "/a\nhi");
    }

    #[test]
    fn hidden_characters_are_spelled_out() {
        assert_eq!(visible("a\u{202E}b\u{200B}c\rd\u{1B}\te\nf"), "a<U+202E>b<U+200B>c<U+000D>d<U+001B>\te\nf");
        assert_eq!(visible("a\u{E0041}\u{AD}\u{3164}\u{2063}"), "a<U+E0041><U+00AD><U+3164><U+2063>");
        assert_eq!(visible("❤\u{FE0F}"), "❤\u{FE0F}");
        assert_eq!(visible("xin chào 你好"), "xin chào 你好");
    }

    #[test]
    fn output_only_for_explicit_decisions() {
        let bash = prompt("Bash", json!({ "command": "ls" })).unwrap();
        assert_eq!(decision(bash.hook_output(&json!({ "decision": "allow" }))), json!({ "behavior": "allow" }));
        assert_eq!(decision(bash.hook_output(&json!({ "decision": "deny" })))["behavior"], "deny");
        for reply in [json!({ "decision": "none" }), json!({ "decision": "yes" }), json!({ "decision": true }), json!({}), Value::Null] {
            assert!(bash.hook_output(&reply).is_none(), "{reply}");
        }
    }

    fn ask() -> Prompt {
        prompt("AskUserQuestion", json!({ "extra": "kept", "questions": [
            { "question": "Color?", "options": [{ "label": "Red" }, { "label": "Blue" }], "multiSelect": false },
            { "question": "Sizes?", "options": [{ "label": "S" }, { "label": "M" }, { "label": "L" }], "multiSelect": true },
        ] })).unwrap()
    }

    #[test]
    fn answers_are_added_to_the_original_input() {
        let d = decision(ask().hook_output(&json!({ "decision": "allow", "answers": { "Color?": ["Blue"], "Sizes?": ["S", "L"] } })));
        assert_eq!(d["updatedInput"]["answers"], json!({ "Color?": "Blue", "Sizes?": "S, L" }));
        assert_eq!(d["updatedInput"]["extra"], "kept");
        assert_eq!(d["updatedInput"]["questions"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn mismatching_answers_produce_no_output() {
        for answers in [
            Value::Null,
            json!({}),
            json!({ "Color?": ["Blue"] }),
            json!({ "Color?": ["Green"], "Sizes?": ["S"] }),
            json!({ "Color?": ["Red", "Blue"], "Sizes?": ["S"] }),
            json!({ "Color?": ["Red"], "Sizes?": [] }),
            json!({ "Color?": ["Red"], "Sizes?": ["S", "S"] }),
            json!({ "Color?": ["Red"], "Sizes?": ["S", 1] }),
            json!({ "Color?": ["Red"], "Other?": ["S"] }),
            json!({ "Color?": ["Red"], "Sizes?": ["S"], "Other?": ["S"] }),
        ] {
            assert!(ask().hook_output(&json!({ "decision": "allow", "answers": answers })).is_none(), "{answers}");
        }
        assert!(ask().hook_output(&json!({ "decision": "allow" })).is_none());
    }

    #[test]
    fn malformed_questions_stay_in_the_terminal() {
        let q = json!({ "question": "Q", "options": [{ "label": "A" }] });
        for questions in [
            json!([]),
            json!([q, q]),
            json!([{ "question": "Q", "options": [] }]),
            json!([{ "question": "Q", "options": [{ "label": "A" }, { "label": "A" }] }]),
            json!([q, q, q, q, q]),
        ] {
            assert!(prompt("AskUserQuestion", json!({ "questions": questions })).is_none(), "{questions}");
        }
        assert!(prompt("AskUserQuestion", json!({})).is_none());
    }

    #[test]
    fn replies_must_be_signed_for_this_request() {
        let dir = std::env::temp_dir().join(format!("agentpet-token-{}", std::process::id()));
        let path = dir.join("gate-token");
        let token = write_token_at(&path).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), token);
        assert_ne!(write_token_at(&path).unwrap(), token);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        }
        let _ = std::fs::remove_dir_all(&dir);
        let reply = r#"{"decision":"allow"}"#;
        let body = |t: &str, n: &str| json!({ "reply": reply, "signature": sign(t, n, reply) }).to_string();
        assert_eq!(check_reply(&body(&token, "n1"), "n1", &token).unwrap()["decision"], "allow");
        assert!(check_reply(&body(&token, "n1"), "n2", &token).is_none(), "replayed");
        assert!(check_reply(&body(&"0".repeat(64), "n1"), "n1", &token).is_none());
        assert!(check_reply(&body("", "n1"), "n1", "").is_none());
        let tampered = json!({ "reply": reply, "signature": sign(&token, "n1", r#"{"decision":"deny"}"#) }).to_string();
        assert!(check_reply(&tampered, "n1", &token).is_none());
        assert!(check_reply(reply, "n1", &token).is_none());
        assert!(check_reply("allow", "n1", &token).is_none());
        assert!(!body(&token, "n1").contains(&token));
    }

    #[test]
    fn config_lists_only_supported_tools() {
        let path = std::env::temp_dir().join(format!("agentpet-gate-{}.json", std::process::id()));
        std::fs::write(&path, r#"{"tools":["Bash","WebFetch"]}"#).unwrap();
        assert_eq!(gated_tools_at(&path), HashSet::from(["Bash".to_string()]));
        std::fs::write(&path, "nope").unwrap();
        assert!(gated_tools_at(&path).is_empty());
        std::fs::remove_file(&path).unwrap();
        assert!(gated_tools_at(&path).is_empty());
    }
}
