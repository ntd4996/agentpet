//! A tiny localhost HTTP listener. The `agentpet hook` CLI (run by each agent's
//! hook) POSTs an event here; we map it to a pet state and emit a Tauri event
//! to the UI (broadcast: pet overlay + Settings both listen). Mirrors the macOS
//! app's unix-socket daemon, but cross-platform.
//!
//! Like the macOS AppDaemon it also:
//! - drains events queued on disk while the app was closed (replayed with
//!   their original timestamps so stale sessions prune instead of resurrecting)
//! - on a Claude `Stop`, reads the transcript to see whether Claude actually
//!   ended by ASKING something, and corrects `done` → `waiting` (the final
//!   state is emitted once , no done-then-waiting double notification)
//! - resolves a human conversation title from the transcript

use serde_json::Value;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Mutex, OnceLock};
use tauri::{AppHandle, Emitter};

pub const HOOK_PORT: u16 = 47628;

/// How long the pet offers a permission request before leaving it to the terminal.
pub const APPROVAL_WAIT: std::time::Duration = std::time::Duration::from_secs(300);

struct Reply {
    decision: String,
    answers: HashMap<String, Vec<String>>,
}

impl Reply {
    fn none() -> Self {
        Reply { decision: "none".into(), answers: HashMap::new() }
    }
}

struct Parked {
    session: String,
    tx: Sender<Reply>,
}

// Permission requests whose hook is waiting for a click, keyed by request id.
// Whoever removes an entry sends its one reply.
fn parked() -> &'static Mutex<HashMap<String, Parked>> {
    static P: OnceLock<Mutex<HashMap<String, Parked>>> = OnceLock::new();
    P.get_or_init(|| Mutex::new(HashMap::new()))
}

fn take_parked(id: &str) -> Option<Parked> {
    parked().lock().ok()?.remove(id)
}

fn take_parked_for(session: &str) -> Option<(String, Parked)> {
    let mut map = parked().lock().ok()?;
    let id = map.iter().find(|(_, p)| p.session == session)?.0.clone();
    map.remove(&id).map(|p| (id, p))
}

/// Tells the windows to take the buttons away. `decided` = the user answered on
/// the pet, so the agent is working again.
fn emit_resolved(app: &AppHandle, id: &str, session: &str, decided: bool) {
    let _ = app.emit(
        "agent-approval-resolved",
        serde_json::json!({ "id": id, "session": session, "decided": decided }),
    );
}

/// Frontend: the user's decision, or "none" when the session was dismissed.
pub fn resolve_approval(app: &AppHandle, id: &str, decision: &str, answers: HashMap<String, Vec<String>>) {
    let Some(p) = take_parked(id) else { return };
    let decided = decision == "allow" || decision == "deny";
    emit_resolved(app, id, &p.session, decided);
    let _ = p.tx.send(if decided { Reply { decision: decision.into(), answers } } else { Reply::none() });
}

/// The session moved on (answered in the terminal, ended, asked again): let the
/// hook go without a decision.
fn drop_approval(app: &AppHandle, session: &str) {
    if let Some((id, p)) = take_parked_for(session) {
        emit_resolved(app, &id, session, false);
        let _ = p.tx.send(Reply::none());
    }
}

/// A permission request our hook wants answered, if the feature is still on.
fn approval_request(body: &str) -> Option<Value> {
    let v: Value = serde_json::from_str(body).ok()?;
    let ours = str_of(&v, "agent") == "claude"
        && str_of(&v, "event") == "PermissionRequest"
        && v.get("approval").map_or(false, Value::is_object)
        && crate::permission::gated_tools().contains(str_of(&v, "tool"));
    ours.then_some(v)
}

/// Shows the request on the pet and holds the hook's HTTP response until it is
/// answered, dropped, or timed out. Registered on the request loop, so a later
/// event for the session always finds it; only the wait runs on its own thread.
fn park_approval(app: &AppHandle, v: Value, req: tiny_http::Request) {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let session = str_of(&v, "session").to_string();
    let nonce = str_of(&v["approval"], "nonce").to_string();
    drop_approval(app, &session);
    let id = format!("{}-{}", session, NEXT.fetch_add(1, Ordering::Relaxed));
    let (tx, rx) = std::sync::mpsc::channel();
    if let Ok(mut map) = parked().lock() {
        map.insert(id.clone(), Parked { session: session.clone(), tx });
    }
    let _ = app.emit("agent-event", serde_json::json!({
        "agent": "claude", "state": "waiting", "session": session, "project": str_of(&v, "project"),
        "message": "", "tool": str_of(&v, "tool"), "event": "PermissionRequest", "ts": v.get("ts"),
        "terminalProgram": str_of(&v, "terminalProgram"), "terminalFocusUrl": str_of(&v, "terminalFocusUrl"),
        "approval": {
            "id": id, "tool": str_of(&v, "tool"),
            "detail": v["approval"]["detail"], "questions": v["approval"]["questions"],
        },
    }));

    let app = app.clone();
    std::thread::spawn(move || {
        let reply = rx.recv_timeout(APPROVAL_WAIT).unwrap_or_else(|_| {
            if take_parked(&id).is_some() {
                emit_resolved(&app, &id, &session, false);
                return Reply::none();
            }
            // Someone took it at the last moment, so their reply is on its way.
            rx.recv().unwrap_or_else(|_| Reply::none())
        });
        let body = crate::permission::reply_json(&nonce, &reply.decision, &reply.answers);
        let _ = req.respond(tiny_http::Response::from_string(body));
    });
}

pub fn start(app: AppHandle) {
    // jcode token usage worker: must exist before the queue replay below so
    // replayed jcode turns are measured too.
    {
        let app = app.clone();
        let tx = crate::jcode_usage::spawn_worker(
            |session| {
                let (home, _) = crate::hooks::jcode_home()?;
                crate::jcode_usage::session_path(session, &home)
            },
            move |session, project, tokens| {
                let _ = app.emit("agent-tokens", serde_json::json!({
                    "agent": "jcode", "session": session, "project": project, "tokens": tokens,
                }));
            },
        );
        let _ = jcode_jobs().set(Mutex::new(tx));
    }
    // Replay events queued while the app was closed (name order = time order).
    if let Some(dir) = crate::cli::queue_dir() {
        if let Ok(entries) = std::fs::read_dir(&dir) {
            let mut names: Vec<_> = entries.flatten().map(|e| e.path()).collect();
            names.sort();
            for path in names {
                if let Ok(body) = std::fs::read_to_string(&path) {
                    for line in body.lines().filter(|l| !l.trim().is_empty()) {
                        handle_event(&app, line);
                    }
                }
                let _ = std::fs::remove_file(&path);
            }
        }
    }

    std::thread::spawn(move || {
        let server = match tiny_http::Server::http(("127.0.0.1", HOOK_PORT)) {
            Ok(s) => s,
            Err(_) => return, // another instance owns the port
        };
        crate::permission::init_token();
        for mut req in server.incoming_requests() {
            let mut body = String::new();
            let _ = req.as_reader().read_to_string(&mut body);
            if let Some(v) = approval_request(&body) {
                park_approval(&app, v, req);
                continue;
            }
            handle_event(&app, &body);
            let _ = req.respond(tiny_http::Response::from_string("ok"));
        }
    });
}

fn str_of<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(|x| x.as_str()).unwrap_or("")
}

/// The jcode usage worker (see jcode_usage.rs), started with the listener.
fn jcode_jobs() -> &'static OnceLock<Mutex<Sender<crate::jcode_usage::Job>>> {
    static J: OnceLock<Mutex<Sender<crate::jcode_usage::Job>>> = OnceLock::new();
    &J
}

/// jcode's hooks carry no token counts: measure the session files at turn
/// start (baseline) and turn end (delta) and feed the pet like Claude/Codex.
fn track_jcode_usage(event: &str, session: &str, project: &str) {
    if event == "session_end" {
        crate::jcode_usage::forget(session);
        return;
    }
    let Some(is_end) = crate::jcode_usage::usage_action(event) else { return };
    if let Some(tx) = jcode_jobs().get() {
        let _ = tx.lock().unwrap_or_else(|e| e.into_inner()).send(crate::jcode_usage::Job {
            session: session.to_string(),
            project: project.to_string(),
            is_end,
        });
    }
}

fn handle_event(app: &AppHandle, body: &str) {
    let Ok(v) = serde_json::from_str::<Value>(body) else { return };
    let agent = str_of(&v, "agent").to_string();
    let event = str_of(&v, "event").to_string();
    let session = str_of(&v, "session").to_string();
    let project = str_of(&v, "project").to_string();
    let message = str_of(&v, "message").to_string();
    let tool = str_of(&v, "tool").to_string();
    let file = str_of(&v, "file").to_string();
    let desc = str_of(&v, "desc").to_string();
    let transcript = str_of(&v, "transcript").to_string();
    let terminal_program = str_of(&v, "terminalProgram").to_string();
    let terminal_focus_url = str_of(&v, "terminalFocusUrl").to_string();
    let ts = v.get("ts").and_then(|x| x.as_u64()).unwrap_or(0);

    if agent == "jcode" {
        track_jcode_usage(&event, &session, &project);
    }

    // Claude Code also sends Notification for the prompt that is still open.
    if agent == "claude"
        && event != "Notification"
        && (crate::statemap::is_session_end(&agent, &event) || crate::statemap::state(&agent, &event).is_some())
    {
        drop_approval(app, &session);
    }

    if crate::statemap::is_session_end(&agent, &event) {
        let _ = app.emit("agent-end", session);
        return;
    }

    // SubagentStop (Claude/Droid) is not a state change, but the subagent burned
    // tokens in its own transcript , feed those before the event is dropped.
    if event == "SubagentStop" && (agent == "claude" || agent == "droid") {
        let subagent = str_of(&v, "subagent").to_string();
        let parent = if !transcript.is_empty() {
            Some(transcript.clone())
        } else if !project.is_empty() && !session.is_empty() {
            crate::transcript::inferred_path(&session, &project)
        } else {
            None
        };
        if let (false, Some(parent)) = (subagent.is_empty(), parent) {
            let app2 = app.clone();
            let sess = session.clone();
            let proj = project.clone();
            let agent2 = agent.clone();
            std::thread::spawn(move || {
                let path = crate::transcript::subagent_transcript_path(&parent, &subagent);
                if let Some(u) = crate::transcript::new_usage_detail(&path) {
                    if u.tokens > 0 {
                        let _ = app2.emit("agent-tokens", serde_json::json!({
                            "agent": agent2, "session": sess, "project": proj, "tokens": u.tokens, "cost": u.cost,
                            "input": u.input, "output": u.output, "cacheRead": u.cache_read, "cacheWrite": u.cache_write,
                        }));
                    }
                }
            });
        }
    }

    let Some(state) = crate::statemap::state(&agent, &event) else { return };

    // Claude's Stop fires identically whether the agent is truly done or just
    // asked the user a question. Resolve the transcript first (fast, local
    // file) and emit exactly one final-state event , like the macOS app.
    let claude_path = if agent == "claude" {
        if !transcript.is_empty() {
            Some(transcript.clone())
        } else if !project.is_empty() && !session.is_empty() {
            crate::transcript::inferred_path(&session, &project)
        } else {
            None
        }
    } else {
        None
    };
    let is_stop_done = event == "Stop" && state == "done";
    // jcode title lookup only on sparse lifecycle events (post_tool fires per tool
    // call). The state event itself is always emitted inline, in order; only the
    // title arrives later, as its own `agent-title` event (see below).
    let jcode_title_lookup = agent == "jcode"
        && matches!(event.as_str(), "session_start" | "turn_start" | "turn_end" | "waiting");
    // Kept for the token events, since `emit_payload` moves session/project/agent.
    let agent_kind = agent.clone();
    let tok_session = session.clone();
    let tok_project = project.clone();

    let emit_payload = move |app: &AppHandle, state: &str, title: Option<String>| {
        let payload = serde_json::json!({
            "agent": agent, "state": state, "session": session, "project": project,
            "message": message, "tool": tool, "file": file, "desc": desc,
            "event": event, "title": title, "ts": ts,
            "terminalProgram": terminal_program, "terminalFocusUrl": terminal_focus_url,
        });
        let _ = app.emit("agent-event", payload);
    };

    if let Some(path) = claude_path {
        let app = app.clone();
        let state = state.to_string();
        std::thread::spawn(move || {
            let title = crate::transcript::title(&path);
            let final_state = if is_stop_done
                && crate::transcript::latest_assistant_text(&path)
                    .map(|t| crate::transcript::looks_like_question(&t))
                    .unwrap_or(false)
            {
                "waiting".to_string()
            } else {
                state
            };
            emit_payload(&app, &final_state, title);
            // Feed the pet: the tokens Claude burned since the last read (delta),
            // plus their estimated USD cost.
            if let Some(u) = crate::transcript::new_usage_detail(&path) {
                if u.tokens > 0 {
                    let _ = app.emit("agent-tokens", serde_json::json!({
                        "agent": "claude", "session": tok_session,
                        "project": tok_project, "tokens": u.tokens, "cost": u.cost,
                        "input": u.input, "output": u.output, "cacheRead": u.cache_read, "cacheWrite": u.cache_write,
                    }));
                }
            }
        });
        return;
    }

    // Codex has no Claude-style transcript; read its rollout JSONL for the tokens
    // it burned, so Codex pets grow like Claude (#29). Path is resolved per event
    // (cached by the offset map inside the reader).
    if agent_kind == "codex" {
        let app2 = app.clone();
        let sess = tok_session.clone();
        let proj = tok_project.clone();
        std::thread::spawn(move || {
            let cwd = if proj.is_empty() { None } else { Some(proj.as_str()) };
            if let Some(path) = crate::transcript::codex_rollout_path_cached(&sess, cwd) {
                if let Some(tokens) = crate::transcript::new_codex_usage_tokens(&path) {
                    if tokens > 0 {
                        let _ = app2.emit("agent-tokens", serde_json::json!({
                            "agent": "codex", "session": sess, "project": proj, "tokens": tokens,
                        }));
                    }
                }
            }
        });
    }

    // Antigravity (agy): its hook payload has no token counts but carries
    // `transcriptPath`; read the usage appended to that transcript since the last
    // event (see antigravity_usage.rs). Off the listener thread.
    if agent_kind == "antigravity" && !transcript.is_empty() {
        let app2 = app.clone();
        let sess = tok_session.clone();
        let proj = tok_project.clone();
        let path = transcript.clone();
        // Events for one path are coalesced: a burst runs one scan plus at most one
        // follow-up, never several concurrent full reads of the same file/DB.
        std::thread::spawn(move || {
            crate::antigravity_usage::coalesce(
                &path,
                || crate::antigravity_usage::new_usage_tokens(&path),
                |tokens| {
                    let _ = app2.emit("agent-tokens", serde_json::json!({
                        "agent": "antigravity", "session": sess, "project": proj, "tokens": tokens,
                    }));
                },
            );
        });
    }

    // The state event goes out inline for every agent, so lifecycle events keep
    // their order (a late `turn_end` can no longer overtake `agent-end` and bring
    // a finished session back as a ghost).
    emit_payload(app, state, None);

    // jcode's hooks carry no title: read it from the session snapshot's head so
    // the bubble and the "finished" notification can name the job. The snapshot
    // lives on the WSL UNC share, so this runs off the listener thread and is
    // sent as a separate `agent-title` event. That event only updates a session
    // that still exists (SessionStore.setTitle), so it can never resurrect one.
    if jcode_title_lookup {
        let app2 = app.clone();
        std::thread::spawn(move || {
            let title = crate::hooks::jcode_home()
                .and_then(|(home, _)| crate::jcode_usage::session_path(&tok_session, &home))
                .and_then(|p| crate::jcode_usage::title_at(&p));
            if let Some(title) = title {
                let _ = app2.emit("agent-title", serde_json::json!({
                    "agent": "jcode", "session": tok_session, "title": title,
                }));
            }
        });
    }
}
