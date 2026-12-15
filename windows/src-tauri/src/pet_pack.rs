use serde::Serialize;
use serde_json::Value;
use std::collections::HashMap;
use std::io::Read;
use std::path::{Component, Path, PathBuf};

pub const ALLOWED_SOUND_EXTS: &[&str] = &["m4a", "mp3", "wav", "aiff"];
pub const MAX_SOUND_BYTES: u64 = 1_048_576; // 1 MB per clip
pub const MAX_MANIFEST_BYTES: u64 = 1_048_576; // 1 MB per pet.json
pub const MAX_LINES_PER_CATEGORY: usize = 20;
pub const MAX_LINE_LENGTH: usize = 120;
pub const MAX_TAP_TIERS: usize = 3;
const SUPPORTED_MESSAGE_KEYS: &[&str] = &["working", "waiting", "done", "celebrate", "idle", "break"];

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PetPackSoundsPayload {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub done: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting: Option<String>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PetPackPayload {
    pub messages: HashMap<String, Vec<String>>,
    pub tap_reactions: Vec<Vec<String>>,
    pub sounds: PetPackSoundsPayload,
}

/// The string items of a JSON array; anything else is skipped, so one wrongly
/// typed optional field doesn't drop the rest of the pack (same as `pack.ts`).
fn string_items(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|items| items.iter().filter_map(|v| v.as_str().map(str::to_owned)).collect())
        .unwrap_or_default()
}

pub fn sanitize_plain_text(raw: &str) -> Option<String> {
    let mut out = String::with_capacity(raw.len().min(MAX_LINE_LENGTH));
    let mut last_was_space = false;

    for ch in raw.chars() {
        let code = ch as u32;
        if matches!(ch, '\n' | '\r' | '\t') || code == 0x2028 || code == 0x2029 {
            if !last_was_space {
                out.push(' ');
                last_was_space = true;
            }
            continue;
        }
        if code < 0x20
            || code == 0x7F
            || (0x80..=0x9F).contains(&code)
            || code == 0x061C
            || (0x200B..=0x200F).contains(&code)
            || (0x202A..=0x202E).contains(&code)
            || code == 0x2060
            || (0x2066..=0x2069).contains(&code)
            || code == 0xFEFF
        {
            continue;
        }
        if ch == ' ' {
            if !last_was_space {
                out.push(' ');
                last_was_space = true;
            }
        } else {
            out.push(ch);
            last_was_space = false;
        }
    }

    let trimmed = out.trim();
    if trimmed.is_empty() {
        return None;
    }
    let capped: String = trimmed.chars().take(MAX_LINE_LENGTH).collect();
    let final_str = capped.trim();
    if final_str.is_empty() {
        None
    } else {
        Some(final_str.to_string())
    }
}

pub fn sanitize_lines(raw: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for line in raw {
        if out.len() >= MAX_LINES_PER_CATEGORY {
            break;
        }
        if let Some(clean) = sanitize_plain_text(line) {
            out.push(clean);
        }
    }
    out
}

pub fn is_safe_slug(slug: &str) -> bool {
    let s = slug.trim();
    !s.is_empty()
        && s != "."
        && s != ".."
        && !s.contains('\0')
        && !s.contains('/')
        && !s.contains('\\')
        && !s.contains(':')
        && !s.contains("..")
}

pub fn is_safe_relative_sound_path(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty()
        || s.contains('\0')
        || s.contains('\\')
        || s.contains(':')
        || s.starts_with('/')
        || s.starts_with('~')
        || s.chars().any(|c| c.is_control())
    {
        return false;
    }
    for seg in s.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return false;
        }
    }
    let path = Path::new(s);
    if path.is_absolute()
        || path.components().any(|c| matches!(c, Component::ParentDir | Component::RootDir | Component::Prefix(_)))
    {
        return false;
    }
    has_allowed_audio_ext(path)
}

fn has_allowed_audio_ext(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| ALLOWED_SOUND_EXTS.contains(&e.to_ascii_lowercase().as_str()))
        .unwrap_or(false)
}

fn audio_mime(path: &Path) -> Option<&'static str> {
    match path.extension()?.to_str()?.to_ascii_lowercase().as_str() {
        "m4a" => Some("audio/mp4"),
        "mp3" => Some("audio/mpeg"),
        "wav" => Some("audio/wav"),
        "aiff" => Some("audio/aiff"),
        _ => None,
    }
}

/// Resolves `rel_path` strictly inside `pack_dir` after resolving symlinks,
/// verifying allowed audio extension on both declared and resolved paths,
/// regular-file status, and the 1 MB file size cap.
pub fn resolve_pack_sound_path(pack_dir: &Path, rel_path: &str) -> Option<PathBuf> {
    let trimmed = rel_path.trim();
    if !is_safe_relative_sound_path(trimmed) {
        return None;
    }
    let canonical_pack = std::fs::canonicalize(pack_dir).ok()?;
    if !canonical_pack.is_dir() {
        return None;
    }
    let candidate = canonical_pack.join(trimmed);
    let canonical_file = std::fs::canonicalize(&candidate).ok()?;
    if !canonical_file.starts_with(&canonical_pack) {
        return None;
    }
    if !has_allowed_audio_ext(&canonical_file) {
        return None;
    }
    let meta = std::fs::metadata(&canonical_file).ok()?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_SOUND_BYTES {
        return None;
    }
    Some(canonical_file)
}

/// Opens `path`, requires a regular file on the opened handle (so a FIFO,
/// device, or directory cannot hang or bypass checks), and reads at most
/// `max_bytes + 1` bytes so oversized files never exhaust memory.
fn read_regular_file_capped(path: &Path, max_bytes: u64) -> Option<Vec<u8>> {
    let file = std::fs::File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() > max_bytes {
        return None;
    }
    let mut buf = Vec::new();
    file.take(max_bytes + 1).read_to_end(&mut buf).ok()?;
    if buf.len() as u64 > max_bytes {
        return None;
    }
    Some(buf)
}

fn read_sound_data_url(pack_dir: &Path, rel_path: Option<&str>) -> Option<String> {
    let resolved = resolve_pack_sound_path(pack_dir, rel_path?)?;
    let mime = audio_mime(&resolved)?;
    let bytes = read_regular_file_capped(&resolved, MAX_SOUND_BYTES)?;
    if bytes.is_empty() {
        return None;
    }
    Some(format!("data:{mime};base64,{}", encode_base64(&bytes)))
}

fn encode_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 { TABLE[((n >> 6) & 0x3f) as usize] as char } else { '=' });
        out.push(if chunk.len() > 2 { TABLE[(n & 0x3f) as usize] as char } else { '=' });
    }
    out
}

pub fn load_pack_from_dir(pack_dir: &Path) -> Option<PetPackPayload> {
    let manifest_path = pack_dir.join("pet.json");
    let raw_bytes = read_regular_file_capped(&manifest_path, MAX_MANIFEST_BYTES)?;
    let manifest: Value = serde_json::from_slice(&raw_bytes).ok()?;
    let raw = manifest.as_object()?;

    let mut messages = HashMap::new();
    if let Some(raw_msgs) = raw.get("messages").and_then(Value::as_object) {
        for (k, lines) in raw_msgs {
            if SUPPORTED_MESSAGE_KEYS.contains(&k.as_str()) {
                let clean = sanitize_lines(&string_items(lines));
                if !clean.is_empty() {
                    messages.insert(k.clone(), clean);
                }
            }
        }
    }

    let mut tap_reactions = Vec::new();
    if let Some(raw_tiers) = raw.get("tapReactions").and_then(Value::as_array) {
        for tier in raw_tiers.iter().take(MAX_TAP_TIERS) {
            let clean = sanitize_lines(&string_items(tier));
            if !clean.is_empty() {
                tap_reactions.push(clean);
            }
        }
    }

    let sound = |event: &str| raw.get("sounds").and_then(|s| s.get(event)).and_then(Value::as_str);
    let sounds = PetPackSoundsPayload {
        done: read_sound_data_url(pack_dir, sound("done")),
        waiting: read_sound_data_url(pack_dir, sound("waiting")),
    };

    Some(PetPackPayload {
        messages,
        tap_reactions,
        sounds,
    })
}

fn local_pets_dir() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".agentpet").join("pets"))
}

/// Loads optional `messages`, `tapReactions`, and validated `sounds` from a
/// local pet pack folder (`~/.agentpet/pets/<slug>/pet.json`), if present.
pub fn load_local_pack_for_slug(slug: &str) -> Option<PetPackPayload> {
    if !is_safe_slug(slug) {
        return None;
    }
    let dir = local_pets_dir()?.join(slug.trim());
    load_pack_from_dir(&dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("agentpet-pack-test-{tag}-{nanos}"));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn optional_fields_missing_returns_empty_payload() {
        let dir = temp_dir("empty");
        std::fs::write(dir.join("pet.json"), r#"{"id":"cat","displayName":"Cat","spritesheetPath":"sheet.png"}"#).unwrap();
        let pack = load_pack_from_dir(&dir).unwrap();
        assert!(pack.messages.is_empty());
        assert!(pack.tap_reactions.is_empty());
        assert_eq!(pack.sounds, PetPackSoundsPayload::default());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wrongly_typed_field_keeps_the_rest_of_the_pack() {
        let dir = temp_dir("wrong-type");
        let manifest = serde_json::json!({
            "messages": { "done": "not a list", "idle": ["ok", 5] },
            "tapReactions": ["not a tier", ["tap"]],
            "sounds": 3
        });
        std::fs::write(dir.join("pet.json"), manifest.to_string()).unwrap();
        let pack = load_pack_from_dir(&dir).unwrap();
        assert_eq!(pack.messages.len(), 1);
        assert_eq!(pack.messages["idle"], vec!["ok".to_string()]);
        assert_eq!(pack.tap_reactions, vec![vec!["tap".to_string()]]);
        assert_eq!(pack.sounds, PetPackSoundsPayload::default());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sanitizes_plain_text_and_enforces_caps() {
        let dir = temp_dir("sanitize");
        let long_line = "a".repeat(200);
        let many: Vec<String> = (1..=30).map(|i| format!("Line {i}")).collect();
        let manifest = serde_json::json!({
            "id": "cat",
            "displayName": "Cat",
            "spritesheetPath": "sheet.png",
            "messages": {
                "done": ["  Hello\nworld\t!\u{0007} ", "Line\u{2028}A\u{2029}B\u{202E}C\u{200B}\u{FEFF}", "   ", long_line],
                "idle": many,
                "unknown": ["Skip me"]
            },
            "tapReactions": [["T1\nline"], ["T2"], ["T3"], ["T4 ignored"]]
        });
        std::fs::write(dir.join("pet.json"), manifest.to_string()).unwrap();

        let pack = load_pack_from_dir(&dir).unwrap();
        assert_eq!(
            pack.messages.get("done").unwrap(),
            &vec!["Hello world !".to_string(), "Line A BC".to_string(), "a".repeat(MAX_LINE_LENGTH)]
        );
        assert_eq!(pack.messages.get("idle").unwrap().len(), MAX_LINES_PER_CATEGORY);
        assert!(!pack.messages.contains_key("unknown"));
        assert_eq!(pack.tap_reactions.len(), MAX_TAP_TIERS);
        assert_eq!(pack.tap_reactions[0], vec!["T1 line".to_string()]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sound_path_checks_extensions_traversal_and_size() {
        let root = temp_dir("paths");
        let pack_dir = root.join("pet-a");
        let sounds_dir = pack_dir.join("sounds");
        std::fs::create_dir_all(&sounds_dir).unwrap();

        for ext in ALLOWED_SOUND_EXTS {
            let f = sounds_dir.join(format!("clip.{ext}"));
            std::fs::write(&f, b"audio").unwrap();
            assert!(resolve_pack_sound_path(&pack_dir, &format!("sounds/clip.{ext}")).is_some());
        }

        std::fs::write(sounds_dir.join("bad.ogg"), b"ogg").unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/bad.ogg").is_none());

        let outside = root.join("secret.wav");
        std::fs::write(&outside, b"outside").unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "../secret.wav").is_none());
        assert!(resolve_pack_sound_path(&pack_dir, &outside.to_string_lossy()).is_none());
        assert!(resolve_pack_sound_path(&pack_dir, "C:\\secret.wav").is_none());
        assert!(resolve_pack_sound_path(&pack_dir, "https://example.com/a.mp3").is_none());
        assert!(!is_safe_relative_sound_path("a.wav:x.mp3"));
        assert!(!is_safe_relative_sound_path("sounds/clip:stream.wav"));

        std::fs::write(sounds_dir.join("empty.wav"), b"").unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/empty.wav").is_none());

        std::fs::write(sounds_dir.join("exact.wav"), vec![1u8; MAX_SOUND_BYTES as usize]).unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/exact.wav").is_some());

        std::fs::write(sounds_dir.join("huge.wav"), vec![1u8; (MAX_SOUND_BYTES + 1) as usize]).unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/huge.wav").is_none());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[test]
    fn sound_path_blocks_symlink_escape_and_allows_in_pack_symlink() {
        use std::os::unix::fs::symlink;
        let root = temp_dir("symlinks");
        let pack_dir = root.join("pet-a");
        let sounds_dir = pack_dir.join("sounds");
        std::fs::create_dir_all(&sounds_dir).unwrap();

        let outside = root.join("outside.m4a");
        std::fs::write(&outside, b"outside").unwrap();
        symlink(&outside, sounds_dir.join("escape.m4a")).unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/escape.m4a").is_none());

        let sibling_dir = root.join("pet-a-other");
        std::fs::create_dir_all(&sibling_dir).unwrap();
        let sibling_file = sibling_dir.join("sneaky.wav");
        std::fs::write(&sibling_file, b"sib").unwrap();
        symlink(&sibling_file, sounds_dir.join("sib.wav")).unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/sib.wav").is_none());

        let real_audio = sounds_dir.join("real.m4a");
        std::fs::write(&real_audio, b"ok").unwrap();
        symlink(&real_audio, sounds_dir.join("alias.m4a")).unwrap();
        assert!(resolve_pack_sound_path(&pack_dir, "sounds/alias.m4a").is_some());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn loads_valid_sound_as_base64_data_url() {
        let dir = temp_dir("dataurl");
        std::fs::create_dir_all(dir.join("sounds")).unwrap();
        std::fs::write(dir.join("sounds/done.wav"), b"RIFF").unwrap();
        std::fs::write(
            dir.join("pet.json"),
            r#"{"id":"cat","displayName":"Cat","spritesheetPath":"sheet.png","sounds":{"done":"sounds/done.wav"}}"#,
        )
        .unwrap();

        let pack = load_pack_from_dir(&dir).unwrap();
        assert_eq!(pack.sounds.done.as_deref(), Some("data:audio/wav;base64,UklGRg=="));
        assert!(pack.sounds.waiting.is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn rejects_oversized_manifest_and_non_regular_files() {
        let dir = temp_dir("capped");
        assert!(read_regular_file_capped(&dir, MAX_MANIFEST_BYTES).is_none());

        let huge_manifest = format!(r#"{{"id":"cat","pad":"{}"}}"#, "x".repeat(MAX_MANIFEST_BYTES as usize));
        std::fs::write(dir.join("pet.json"), huge_manifest).unwrap();
        assert!(load_pack_from_dir(&dir).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
