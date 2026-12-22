pub mod antigravity_usage;
pub mod cli;
pub mod geometry;
pub mod hooks;
pub mod jcode;
pub mod jcode_usage;
pub mod limits;
mod permission;
pub mod server;
pub mod statemap;
pub mod transcript;

use std::sync::Mutex;
use std::time::Duration;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{Emitter, Manager, PhysicalPosition, WebviewUrl, WebviewWindowBuilder};

/// Tray menu items kept around so the language switcher can re-label them live.
struct TrayItems {
    show_pet: tauri::menu::CheckMenuItem<tauri::Wry>,
    sessions: MenuItem<tauri::Wry>,
    settings: MenuItem<tauri::Wry>,
    updates: MenuItem<tauri::Wry>,
    quit: MenuItem<tauri::Wry>,
    tray: tauri::tray::TrayIcon<tauri::Wry>,
}

/// The pet's opaque region in physical pixels, relative to the window's top-left.
/// The frontend reports this (canvas + visible bubble) so the background thread
/// can make the transparent rest of the window click-through.
#[derive(Default)]
#[cfg_attr(not(windows), allow(dead_code))]
struct HitRect {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}

/// Append a line to %APPDATA%/AgentPet/debug.log , lightweight field
/// diagnostics for the Windows build (no console there).
fn dlog(msg: &str) {
    if let Some(p) = dirs::config_dir().map(|d| d.join("AgentPet").join("debug.log")) {
        if let Some(dir) = p.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(p) {
            use std::io::Write;
            let ts = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0);
            let _ = writeln!(f, "[{ts}] {msg}");
        }
    }
}

#[tauri::command]
fn log_debug(msg: String) {
    dlog(&msg);
}

fn pos_file() -> Option<std::path::PathBuf> {
    dirs::config_dir().map(|d| d.join("AgentPet").join("pos"))
}

fn read_pos() -> Option<(i32, i32)> {
    let s = std::fs::read_to_string(pos_file()?).ok()?;
    let (a, b) = s.trim().split_once(',')?;
    Some((a.trim().parse().ok()?, b.trim().parse().ok()?))
}

fn write_pos(x: i32, y: i32) {
    if let Some(p) = pos_file() {
        if let Some(d) = p.parent() {
            let _ = std::fs::create_dir_all(d);
        }
        let _ = std::fs::write(p, format!("{x},{y}"));
    }
}

/// Report the pet's opaque rectangle (physical px, window-relative) so empty
/// transparent areas of the overlay let clicks pass through to apps below.
#[tauri::command]
fn set_hit_rect(app: tauri::AppHandle, window: tauri::WebviewWindow, x: f64, y: f64, w: f64, h: f64, sprite: Option<[f64; 4]>) {
    // Also remembered per window label, so the stats card can anchor on the pet
    // that opened it (split pets each have their own rect).
    if let Ok(mut m) = hit_rects().lock() {
        m.insert(window.label().to_string(), (x, y, w, h));
    }
    // The global rect drives the MAIN pet's click-through loop and off-screen
    // clamp, so split `pet-<projectId>` windows must not overwrite it.
    if window.label() != "pet" {
        return;
    }
    if let Some(state) = app.try_state::<Mutex<HitRect>>() {
        if let Ok(mut r) = state.lock() {
            *r = HitRect { x, y, w, h };
        }
    }
    if let Ok(mut r) = sprite_rect().lock() {
        *r = sprite.map(|[sx, sy, sw, sh]| (sx, sy, sw, sh)).unwrap_or((x, y, w, h));
    }
}

/// The main pet's sprite alone (physical px, window-relative), without the
/// bubble. The off-screen clamp uses this: clamping the bubble too pushed a pet
/// parked at the top edge down while a bubble showed, and it stayed there.
fn sprite_rect() -> &'static Mutex<(f64, f64, f64, f64)> {
    static S: std::sync::OnceLock<Mutex<(f64, f64, f64, f64)>> = std::sync::OnceLock::new();
    S.get_or_init(|| Mutex::new((0.0, 0.0, 0.0, 0.0)))
}

/// Last reported hit rect (x, y, w, h in physical px, window-relative) by window label.
fn hit_rects() -> &'static Mutex<std::collections::HashMap<String, (f64, f64, f64, f64)>> {
    static M: std::sync::OnceLock<Mutex<std::collections::HashMap<String, (f64, f64, f64, f64)>>> =
        std::sync::OnceLock::new();
    M.get_or_init(|| Mutex::new(std::collections::HashMap::new()))
}

/// The separate clickable parts (bubble, sprite) in physical px, window-relative.
/// Click-through uses these; the union in `HitRect` is only the visible bounds.
fn hit_parts() -> &'static Mutex<Vec<(f64, f64, f64, f64)>> {
    static P: std::sync::OnceLock<Mutex<Vec<(f64, f64, f64, f64)>>> = std::sync::OnceLock::new();
    P.get_or_init(|| Mutex::new(Vec::new()))
}

#[tauri::command]
fn set_hit_parts(window: tauri::WebviewWindow, parts: Vec<[f64; 4]>) {
    // Only the main pet's click-through loop reads this: split `pet-<projectId>`
    // windows run the same frontend and must not overwrite its region.
    if window.label() != "pet" {
        return;
    }
    if let Ok(mut p) = hit_parts().lock() {
        *p = parts.into_iter().map(|[x, y, w, h]| (x, y, w, h)).collect();
    }
}

fn lang_file() -> Option<std::path::PathBuf> {
    dirs::config_dir().map(|d| d.join("AgentPet").join("lang"))
}

fn read_lang() -> String {
    lang_file()
        .and_then(|p| std::fs::read_to_string(p).ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "en".into())
}

fn write_lang(code: &str) {
    if let Some(p) = lang_file() {
        if let Some(d) = p.parent() {
            let _ = std::fs::create_dir_all(d);
        }
        let _ = std::fs::write(p, code);
    }
}

/// Localised tray labels (the only app text on the Rust side).
fn tray_labels(code: &str) -> (&'static str, &'static str, &'static str, &'static str, &'static str) {
    match code {
        "vi" => ("Hiện pet", "Phiên làm việc", "Cài đặt", "Kiểm tra cập nhật", "Thoát AgentPet"),
        "zh" => ("显示宠物", "会话", "设置", "检查更新", "退出 AgentPet"),
        "zh-TW" => ("顯示寵物", "工作階段", "設定", "檢查更新", "結束 AgentPet"),
        _ => ("Show pet", "Sessions", "Settings", "Check for updates", "Quit AgentPet"),
    }
}

// These touch config files, jcode's on a `\\wsl.localhost` share, and enabling
// jcode may run `wsl.exe`. Sync commands run on the main thread and would freeze
// the UI while WSL boots, so they go to the blocking pool.
#[tauri::command]
async fn list_agents() -> Vec<hooks::AgentInfo> {
    tauri::async_runtime::spawn_blocking(hooks::catalog).await.unwrap_or_default()
}

#[tauri::command]
async fn is_installed(kind: String) -> bool {
    tauri::async_runtime::spawn_blocking(move || hooks::is_installed(&kind)).await.unwrap_or(false)
}

#[tauri::command]
async fn toggle_install(kind: String) -> Result<bool, String> {
    tauri::async_runtime::spawn_blocking(move || hooks::toggle(&kind))
        .await
        .map_err(|e| e.to_string())?
}

/// True while the left mouse button is held (a drag in progress), so the
/// off-screen fix waits for the drop instead of fighting the drag.
fn mouse_down() -> bool {
    #[cfg(windows)]
    {
        #[link(name = "user32")]
        extern "system" {
            fn GetAsyncKeyState(vkey: i32) -> i16;
        }
        const VK_LBUTTON: i32 = 0x01;
        // SAFETY: plain Win32 query with no pointers; high bit = currently down.
        unsafe { (GetAsyncKeyState(VK_LBUTTON) as u16 & 0x8000) != 0 }
    }
    #[cfg(not(windows))]
    {
        // simplify: no global button query here; the 1 s save cadence
        // (tick % 33) rarely lands mid-drag. Upgrade: track the drag in JS.
        false
    }
}

/// Drags the pet window by polling the cursor while the left button is held.
/// `startDragging` (a native caption drag) makes Windows refuse to move a
/// window's top edge above the screen top, so the pet's empty top margin
/// (bubble room) kept it from reaching the top of the screen. Moving the
/// window ourselves has no such limit; the drop-time clamp in the background
/// loop still keeps the sprite itself on a screen.
#[tauri::command]
fn drag_pet(#[cfg_attr(not(windows), allow(unused_variables))] app: tauri::AppHandle, window: tauri::WebviewWindow) {
    // The window that was pressed (main pet or a split `pet-<projectId>`), not a
    // hard-coded "pet": otherwise pressing a project pet moved the main one.
    let win = window;
    #[cfg(windows)]
    {
        let (Ok(c0), Ok(w0)) = (app.cursor_position(), win.outer_position()) else {
            let _ = win.start_dragging();
            return;
        };
        std::thread::spawn(move || {
            while mouse_down() {
                if let Ok(c) = app.cursor_position() {
                    let x = w0.x + (c.x - c0.x).round() as i32;
                    let y = w0.y + (c.y - c0.y).round() as i32;
                    let _ = win.set_position(PhysicalPosition::new(x, y));
                }
                std::thread::sleep(Duration::from_millis(8));
            }
        });
    }
    #[cfg(not(windows))]
    {
        let _ = win.start_dragging();
    }
}

/// Window creation MUST NOT run inside a sync command / menu callback on
/// Windows (the webview build deadlocks against the blocked event loop), so
/// every caller goes through this thread-spawning wrapper.
fn open_settings_impl(app: tauri::AppHandle) {
    std::thread::spawn(move || {
        dlog("open_settings: worker thread");
        if let Some(w) = app.get_webview_window("settings") {
            dlog("open_settings: existing window, showing");
            let _ = w.show();
            let _ = w.unminimize();
            let _ = w.set_focus();
            return;
        }
        match WebviewWindowBuilder::new(&app, "settings", WebviewUrl::App("settings.html".into()))
            .title("AgentPet")
            .inner_size(640.0, 620.0)
            .resizable(false)
            .build()
        {
            Ok(_) => dlog("open_settings: window created"),
            Err(e) => dlog(&format!("open_settings: BUILD FAILED: {e}")),
        }
    });
}

/// Plays the default done/waiting sound natively (port of the macOS
/// SoundSettings, which plays the system sounds Glass/Submarine via NSSound).
/// The toast itself is sent with `<audio silent="true"/>` (winrt-notification's
/// default when no sound is set), and the old WebAudio fallback was a 0.13 s
/// beep at gain 0.05, so on Windows "done" was effectively silent. Playing the
/// .wav by file name also works when the Windows sound scheme is "No Sounds".
#[tauri::command]
fn play_sound(event: String) {
    #[cfg(windows)]
    {
        #[link(name = "winmm")]
        extern "system" {
            fn PlaySoundW(psz: *const u16, hmod: *mut std::ffi::c_void, flags: u32) -> i32;
        }
        const SND_ASYNC: u32 = 0x0001;
        const SND_NODEFAULT: u32 = 0x0002;
        const SND_FILENAME: u32 = 0x0002_0000;
        let file = if event == "waiting" { "Windows Notify Messaging.wav" } else { "Windows Notify System Generic.wav" };
        let windir = std::env::var("WINDIR").unwrap_or_else(|_| r"C:\Windows".into());
        let path = format!(r"{}\Media\{}", windir, file);
        let wide: Vec<u16> = path.encode_utf16().chain(std::iter::once(0)).collect();
        // SAFETY: `wide` is a NUL-terminated UTF-16 path that outlives the call;
        // SND_ASYNC makes winmm copy what it needs before returning.
        unsafe { PlaySoundW(wide.as_ptr(), std::ptr::null_mut(), SND_ASYNC | SND_NODEFAULT | SND_FILENAME); }
    }
    #[cfg(not(windows))]
    let _ = event; // Linux build keeps the WebAudio chime (see main.ts)
}

/// Subscription limits for the Care tab and the pet's "limit low" mood. Only
/// percentages and reset times cross into the webview, never the token.
#[tauri::command]
async fn get_limits() -> Vec<limits::LimitProvider> {
    // default_paths() only reads a cache (no wsl.exe), so it is cheap; the file
    // reads themselves run on the blocking pool inside probe_claude.
    limits::probe_claude(limits::default_paths()).await.into_iter().collect()
}

#[tauri::command]
async fn open_settings(app: tauri::AppHandle) {
    dlog("open_settings called");
    open_settings_impl(app);
}

/// Open an external link in the default browser (About tab buttons).
#[tauri::command]
fn open_url(url: String) {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return;
    }
    #[cfg(windows)]
    {
        let _ = std::process::Command::new("cmd").args(["/c", "start", "", &url]).spawn();
    }
    #[cfg(target_os = "macos")]
    {
        let _ = std::process::Command::new("open").arg(&url).spawn();
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let _ = std::process::Command::new("xdg-open").arg(&url).spawn();
    }
}

/// Bring the terminal running a session to the front when its bubble row is
/// clicked. Warp exports a `warp://session/<uuid>` deep link that focuses the
/// exact pane , the one reliable cross-platform "focus exact tab". Other
/// terminals have no dependable tab-focus API on Windows/Linux, so we only
/// best-effort activate the app on macOS (where the Tauri build is dev-only).
/// A safe `warp://session/<uuid>` deep link: scheme + only URL-safe characters,
/// so it can never carry shell metacharacters into `cmd /c start`.
fn is_safe_warp_url(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("warp://") else { return false };
    !rest.is_empty()
        && rest
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '/' | '-'))
}

#[tauri::command]
fn focus_terminal(program: String, focus_url: String) {
    if is_safe_warp_url(&focus_url) {
        #[cfg(windows)]
        { let _ = std::process::Command::new("cmd").args(["/c", "start", "", &focus_url]).spawn(); }
        #[cfg(target_os = "macos")]
        { let _ = std::process::Command::new("open").arg(&focus_url).spawn(); }
        #[cfg(all(unix, not(target_os = "macos")))]
        { let _ = std::process::Command::new("xdg-open").arg(&focus_url).spawn(); }
        return;
    }
    #[cfg(target_os = "macos")]
    {
        let app = match program.as_str() {
            "Apple_Terminal" => Some("Terminal"),
            "iTerm.app" => Some("iTerm"),
            _ => None,
        };
        if let Some(a) = app {
            let _ = std::process::Command::new("open").args(["-a", a]).spawn();
        }
    }
    let _ = program;
}

/// The user's answer to a permission request shown on the pet (see
/// server::park_approval).
#[tauri::command]
fn resolve_approval(
    app: tauri::AppHandle,
    id: String,
    decision: String,
    answers: Option<std::collections::HashMap<String, Vec<String>>>,
) {
    crate::server::resolve_approval(&app, &id, &decision, answers.unwrap_or_default());
}

#[tauri::command]
fn get_permission_gate() -> bool {
    !permission::gated_tools().is_empty()
}

#[tauri::command]
async fn set_permission_gate(on: bool) -> Result<(), String> {
    permission::set_enabled(on).map_err(|e| e.to_string())?;
    // Hooks installed by an older version lack PermissionRequest.
    if on { hooks::refresh_claude().map_err(|e| e.to_string())?; }
    Ok(())
}

/// Split-pet: ensure exactly one extra pet window `pet-<projectId>` exists per
/// configured project, cloning the main pet's chrome. Each loads `index.html`
/// with a `?project=<id>` query so its script shows only that project. Closing
/// happens for any `pet-*` window no longer in the list (merge back). With split
/// off, the frontend calls this with an empty list, so all extras close.
#[tauri::command]
fn sync_project_windows(app: tauri::AppHandle, projects: Vec<String>) {
    use std::collections::HashSet;
    let want: HashSet<String> = projects.iter().map(|id| format!("pet-{id}")).collect();
    for (label, win) in app.webview_windows() {
        if label.starts_with("pet-") && !want.contains(&label) {
            let _ = win.close();
        }
    }
    for (i, id) in projects.iter().enumerate() {
        let label = format!("pet-{id}");
        if app.get_webview_window(&label).is_some() {
            continue;
        }
        let url = format!("index.html?project={id}");
        let _ = WebviewWindowBuilder::new(&app, &label, WebviewUrl::App(url.into()))
            .title("AgentPet")
            .inner_size(260.0, 320.0)
            .position(1200.0 - (i as f64 + 1.0) * 60.0, 600.0)
            .transparent(true)
            .decorations(false)
            .always_on_top(true)
            .skip_taskbar(true)
            .resizable(false)
            .shadow(false)
            .focused(false)
            .build();
    }
}

/// Persist the chosen language (for the tray on next launch) and re-label the
/// tray menu items now. Called by the Settings language switcher.
#[tauri::command]
fn set_lang(app: tauri::AppHandle, code: String) {
    write_lang(&code);
    let (p, ss, s, u, q) = tray_labels(&code);
    if let Some(items) = app.try_state::<Mutex<TrayItems>>() {
        if let Ok(it) = items.lock() {
            let _ = it.show_pet.set_text(p);
            let _ = it.sessions.set_text(ss);
            let _ = it.settings.set_text(s);
            let _ = it.updates.set_text(u);
            let _ = it.quit.set_text(q);
        }
    }
}

/// Live agent counts from the pet window → tray tooltip (the macOS app shows
/// the count next to the menu bar icon; the Windows tray equivalent).
#[tauri::command]
fn set_tray_status(app: tauri::AppHandle, working: u32, waiting: u32) {
    if let Some(items) = app.try_state::<Mutex<TrayItems>>() {
        if let Ok(it) = items.lock() {
            let tip = if waiting > 0 {
                format!("AgentPet , {waiting} waiting for you")
            } else if working > 0 {
                format!("AgentPet , {working} working")
            } else {
                "AgentPet".to_string()
            };
            let _ = it.tray.set_tooltip(Some(tip));
        }
    }
}

#[tauri::command]
fn get_pet_visible(app: tauri::AppHandle) -> bool {
    app.get_webview_window("pet")
        .and_then(|w| w.is_visible().ok())
        .unwrap_or(true)
}

/// Show the popover (the macOS menu-bar popover equivalent) near the cursor.
fn show_popover(app: &tauri::AppHandle) {
    show_transient(app, "popover", "popover.html", 430.0, "popover-shown", None);
}

/// Show the pet's stats card (the macOS right-click PetStatsView) near the
/// cursor. `pet` is the slug of the pet that was right-clicked (split-pet
/// windows each raise their own pet).
fn show_stats(app: &tauri::AppHandle, pet: Option<String>) {
    let url = match &pet {
        Some(p) => format!("stats.html?pet={}", url_component(p)),
        None => "stats.html".to_string(),
    };
    show_transient(app, "stats", &url, 600.0, "stats-shown", pet);
}

/// Percent-encodes everything but unreserved URL characters.
fn url_component(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

/// Runs `f` on the main thread and waits for its result. Monitor queries need
/// this: on Linux Tauri reads monitor details through GDK on the calling thread,
/// and X11 calls from a second thread end the app with an X error.
fn on_main<T: Send + 'static>(app: &tauri::AppHandle, f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let (tx, rx) = std::sync::mpsc::channel();
    app.run_on_main_thread(move || { let _ = tx.send(f()); }).ok()?;
    rx.recv().ok()
}

/// Hangs the stats card off a pet window like the macOS popover (above the pet
/// when it fits, else below, else beside it; see `geometry::place_card`) and
/// tells the card where its arrow goes. Also re-run when the card resizes, so it
/// never grows over the pet.
/// Height (logical px) the card's content wants, reported by stats.ts.
static STATS_WANT_H: Mutex<Option<f64>> = Mutex::new(None);
/// Label of the pet window the card is anchored on (the one that was right-clicked).
static STATS_ANCHOR: Mutex<String> = Mutex::new(String::new());

fn place_stats(app: &tauri::AppHandle, win: &tauri::WebviewWindow, base_h: f64) {
    let anchor = STATS_ANCHOR.lock().map(|g| g.clone()).unwrap_or_default();
    let Some(pet) = app
        .get_webview_window(&anchor)
        .or_else(|| app.get_webview_window("pet"))
    else { return };
    let (Ok(pp), Ok(ps)) = (pet.outer_position(), pet.outer_size()) else { return };
    let centre = (pp.x + ps.width as i32 / 2, pp.y + ps.height as i32 / 2);
    // Scale of the monitor the card will be on (the pet's), not of the one the
    // stats window sits on right now: on mixed-DPI setups the first placement
    // would otherwise be sized for the wrong monitor.
    let (handle, anchor) = (app.clone(), pet.clone());
    let target_mon = on_main(app, move || {
        handle
            .monitor_from_point(centre.0 as f64, centre.1 as f64)
            .ok()
            .flatten()
            .or_else(|| anchor.current_monitor().ok().flatten())
    })
    .flatten();
    let win_sf = win.scale_factor().unwrap_or(1.0);
    let sf = target_mon.as_ref().map(|m| m.scale_factor()).unwrap_or(win_sf);
    let want_h = STATS_WANT_H.lock().ok().and_then(|g| *g).unwrap_or(base_h);
    // Windows keeps an invisible resize border around undecorated windows
    // (outer is 16 px wider than inner here); place by the outer rect.
    let frame = match (win.outer_size(), win.inner_size()) {
        (Ok(o), Ok(i)) => ((o.width as i32 - i.width as i32).max(0), (o.height as i32 - i.height as i32).max(0)),
        _ => (0, 0),
    };
    // The frame was measured at the window's current scale: convert to the target's.
    let k = if win_sf > 0.0 { sf / win_sf } else { 1.0 };
    let frame = ((frame.0 as f64 * k).round() as i32, (frame.1 as f64 * k).round() as i32);
    let size = ((316.0 * sf).round() as i32 + frame.0, (want_h * sf).round() as i32 + frame.1);
    let pet_rect = (pp.x, pp.y, ps.width as i32, ps.height as i32);
    // Anchor on what is drawn (sprite + bubble, from the click-through hit
    // rect), not the whole 260x320 window, so the card hugs the pet.
    let pet_rect = hit_rects()
        .lock()
        .ok()
        .and_then(|m| m.get(pet.label()).copied())
        .filter(|&(_, _, w, h)| w > 0.0 && h > 0.0)
        .map(|(x, y, w, h)| (pp.x + x as i32, pp.y + y as i32, w as i32, h as i32))
        .unwrap_or(pet_rect);
    let area = target_mon
        .map(|m| {
            let wa = m.work_area();
            (wa.position.x, wa.position.y, wa.size.width as i32, wa.size.height as i32)
        });
    let Some(area) = area else { return };
    let p = geometry::place_card(size, pet_rect, area);
    // Capped to the room on that side; the card body scrolls (stats.ts/CSS).
    let inner_h = (size.1.min(p.max_h) - frame.1).max(1);
    let _ = win.set_size(tauri::PhysicalSize::new((size.0 - frame.0) as u32, inner_h as u32));
    let _ = win.set_position(PhysicalPosition::new(p.x, p.y));
    let _ = win.emit(
        "stats-anchor",
        serde_json::json!({ "edge": p.edge.as_str(), "offset": p.arrow as f64 / sf }),
    );
}

/// stats.ts reports how tall its content is; Rust sizes and places the card
/// (one owner for both, so a resize can never push the card over the pet).
#[tauri::command]
fn stats_resized(app: tauri::AppHandle, height: f64) {
    if let Ok(mut g) = STATS_WANT_H.lock() {
        *g = Some(height.clamp(200.0, 1200.0));
    }
    if let Some(win) = app.get_webview_window("stats") {
        place_stats(&app, &win, 600.0);
    }
}

/// A frameless, always-on-top window that hides when it loses focus, placed
/// near the cursor and clamped onto that monitor. Created on first use.
fn show_transient(app: &tauri::AppHandle, label: &str, url: &str, base_h: f64, event: &str, payload: Option<String>) {
    let win = match app.get_webview_window(label) {
        Some(w) => w,
        None => {
            match WebviewWindowBuilder::new(app, label, WebviewUrl::App(url.into()))
                .title("AgentPet")
                .inner_size(if label == "stats" { 316.0 } else { 300.0 }, base_h)
                .decorations(false)
                .transparent(true)
                // Without this Windows draws a 1px DWM border around the whole
                // (mostly transparent) window: a white line floating above the card.
                // Only the stats card needs it; the popover keeps its shadow.
                .shadow(label != "stats")
                .always_on_top(true)
                .skip_taskbar(true)
                .resizable(false)
                .focused(true)
                .visible(false)
                .build()
            {
                Ok(w) => {
                    dlog(&format!("{label}: window created"));
                    // Transient popover: losing focus hides it (Rust-side net,
                    // independent of the webview's own blur listener).
                    let wh = w.clone();
                    w.on_window_event(move |ev| {
                        if let tauri::WindowEvent::Focused(false) = ev {
                            let _ = wh.hide();
                        }
                    });
                    w
                }
                Err(e) => {
                    dlog(&format!("{label}: BUILD FAILED: {e}"));
                    return;
                }
            }
        }
    };
    if label == "stats" {
        place_stats(app, &win, base_h);
    } else if let Ok(cur) = app.cursor_position() {
        // Quick popover (tray): near the cursor, clamped onto that monitor.
        let sf = win.scale_factor().unwrap_or(1.0);
        let (w, h) = match win.outer_size() {
            Ok(sz) if sz.height > 50 => (sz.width as f64, sz.height as f64),
            _ => (300.0 * sf, base_h * sf),
        };
        let mut x = cur.x - w / 2.0;
        let mut y = cur.y - h - 12.0; // prefer above the cursor (tray at bottom)
        let handle = app.clone();
        if let Some(Ok(Some(mon))) = on_main(app, move || handle.monitor_from_point(cur.x, cur.y)) {
            let mp = mon.position();
            let ms = mon.size();
            if y < mp.y as f64 {
                y = cur.y + 12.0; // no room above , drop below
            }
            x = x.max(mp.x as f64).min(mp.x as f64 + ms.width as f64 - w);
            y = y.max(mp.y as f64).min(mp.y as f64 + ms.height as f64 - h);
        }
        let _ = win.set_position(PhysicalPosition::new(x, y));
    }
    let _ = win.show();
    let _ = win.set_focus();
    let _ = win.emit(event, payload);
}

#[tauri::command]
async fn open_stats(app: tauri::AppHandle, window: tauri::WebviewWindow, pet: Option<String>) {
    // Anchor the card on the pet window that was right-clicked (main or split).
    if let Ok(mut a) = STATS_ANCHOR.lock() {
        *a = window.label().to_string();
    }
    std::thread::spawn(move || show_stats(&app, pet));
}

#[tauri::command]
async fn open_popover(app: tauri::AppHandle) {
    dlog("open_popover called");
    std::thread::spawn(move || show_popover(&app));
}

/// Show/hide the pet overlay (tray toggle , the macOS "Show pet" switch).
#[tauri::command]
fn set_pet_visible(app: tauri::AppHandle, visible: bool) {
    if let Some(win) = app.get_webview_window("pet") {
        if visible {
            let _ = win.show();
        } else {
            let _ = win.hide();
        }
    }
    if let Some(p) = dirs::config_dir().map(|d| d.join("AgentPet").join("petvisible")) {
        let _ = std::fs::write(p, if visible { "1" } else { "0" });
    }
    if let Some(items) = app.try_state::<Mutex<TrayItems>>() {
        if let Ok(it) = items.lock() {
            let _ = it.show_pet.set_checked(visible);
        }
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        // Must be the first plugin: a second launch (double-clicking the
        // shortcut while the app runs) exits immediately and the running
        // instance opens Settings instead , no duplicate pets.
        .plugin(tauri_plugin_single_instance::init(|app, _argv, _cwd| {
            open_settings_impl(app.clone());
        }))
        .plugin(tauri_plugin_autostart::init(
            tauri_plugin_autostart::MacosLauncher::LaunchAgent,
            None,
        ))
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_updater::Builder::new().build())
        .plugin(tauri_plugin_process::init())
        .invoke_handler(tauri::generate_handler![
            list_agents,
            is_installed,
            toggle_install,
            open_settings,
            open_url,
            focus_terminal,
            resolve_approval,
            get_permission_gate,
            set_permission_gate,
            sync_project_windows,
            set_lang,
            set_tray_status,
            set_pet_visible,
            get_pet_visible,
            open_popover,
            open_stats,
            stats_resized,
            drag_pet,
            log_debug,
            set_hit_rect,
            play_sound,
            get_limits,
            set_hit_parts
        ])
        .setup(|app| {
            // Re-apply newly-added hook events for users who already enabled a
            // hook, without blocking startup on config or WSL I/O.
            std::thread::spawn(hooks::migrate_installed_hooks);

            // Feed the pet only what is spent from now on: transcripts are read
            // from the start again on every launch, and a resumed session copies
            // earlier replies into its new file.
            transcript::count_usage_from_now();
            server::start(app.handle().clone());
            app.manage(Mutex::new(HitRect::default()));

            // Restore where the user last dragged the pet. First run (no saved
            // position) parks it near the bottom-right of the primary screen;
            // the LogicalPosition keeps it on-screen on smaller/HiDPI displays.
            if let Some(win) = app.get_webview_window("pet") {
                // Only restore a saved position that still lands on a monitor
                // (displays may have been unplugged/rearranged since last run).
                let on_screen = |x: i32, y: i32| {
                    win.available_monitors().map_or(false, |mons| {
                        mons.iter().any(|m| {
                            let p = m.position();
                            let s = m.size();
                            x >= p.x
                                && x < p.x + s.width as i32
                                && y >= p.y
                                && y < p.y + s.height as i32
                        })
                    })
                };
                if let Some((px, py)) = read_pos().filter(|&(x, y)| on_screen(x, y)) {
                    let _ = win.set_position(PhysicalPosition::new(px, py));
                } else if let Ok(Some(mon)) = win.primary_monitor() {
                    let s = mon.scale_factor();
                    let sz = mon.size();
                    let x = (sz.width as f64 / s) - 260.0 - 40.0;
                    let y = (sz.height as f64 / s) - 320.0 - 70.0;
                    let _ = win.set_position(tauri::LogicalPosition::new(x.max(0.0), y.max(0.0)));
                }
            }

            // Background loop: (1) make transparent areas of the overlay
            // click-through by toggling cursor-event capture based on whether the
            // cursor is over the pet's opaque rect (cross-platform via tao), and
            // (2) persist the pet's position so it survives a restart.
            let handle = app.handle().clone();
            std::thread::spawn(move || {
                let mut last_ignore: Option<bool> = None;
                let mut flip_logs: u32 = 0;
                let mut last_saved = read_pos();
                let mut tick: u32 = 0;
                loop {
                    std::thread::sleep(Duration::from_millis(30));
                    let Some(win) = handle.get_webview_window("pet") else {
                        continue;
                    };

                    // Cross-platform (tao): cursor + window in physical px.
                    // Fail-safe: while the hit rect is unknown (webview still
                    // booting) or the cursor can't be read, keep the window
                    // INTERACTIVE , a clickable pet beats an untouchable one.
                    match (handle.cursor_position(), win.outer_position()) {
                        (Ok(cur), Ok(wp)) => {
                            let rect = handle
                                .try_state::<Mutex<HitRect>>()
                                .and_then(|s| s.lock().ok().map(|r| (r.x, r.y, r.w, r.h)));
                            let parts = hit_parts().lock().map(|p| p.clone()).unwrap_or_default();
                            let inside = match rect {
                                Some((x, y, w, h)) if w > 0.0 => {
                                    let rx = cur.x - wp.x as f64;
                                    let ry = cur.y - wp.y as f64;
                                    if parts.is_empty() {
                                        rx >= x && rx <= x + w && ry >= y && ry <= y + h
                                    } else {
                                        // Any part counts; the empty space between a wide bubble and
                                        // a narrow pet is click-through.
                                        parts.iter().any(|&(px, py, pw, ph)| rx >= px && rx <= px + pw && ry >= py && ry <= py + ph)
                                    }
                                }
                                _ => true, // no rect yet , stay interactive
                            };
                            // ignore_cursor_events = true -> clicks pass through.
                            let mut ignore = !inside;
                            // Never switch to click-through mid-drag: the pet may
                            // move under the cursor and the drag would be dropped.
                            if ignore && last_ignore == Some(false) && mouse_down() {
                                ignore = false;
                            }
                            if Some(ignore) != last_ignore {
                                let _ = win.set_ignore_cursor_events(ignore);
                                last_ignore = Some(ignore);
                                if flip_logs < 30 {
                                    flip_logs += 1;
                                    dlog(&format!(
                                        "hit flip: ignore={ignore} cur=({:.0},{:.0}) win=({},{}) rect={:?}",
                                        cur.x, cur.y, wp.x, wp.y, rect
                                    ));
                                }
                            }
                        }
                        (Err(e), _) => {
                            if last_ignore != Some(false) {
                                dlog(&format!("cursor_position error: {e} , forcing interactive"));
                                let _ = win.set_ignore_cursor_events(false);
                                last_ignore = Some(false);
                            }
                        }
                        _ => {}
                    }

                    tick = tick.wrapping_add(1);
                    if tick % 33 == 0 {
                        if let Ok(mut p) = win.outer_position() {
                            // A pet dropped past an edge (or outside every
                            // monitor) comes back onto the nearest work area
                            // before it is saved there (macOS fix, PR #67).
                            // Only once the mouse is released, so an ongoing
                            // drag is never fought.
                            if !mouse_down() {
                                let w = win.clone();
                                if let (Ok(size), Some(Ok(mons))) = (win.outer_size(), on_main(&handle, move || w.available_monitors())) {
                                    let areas: Vec<geometry::Rect> = mons.iter().map(|m| {
                                        let wa = m.work_area();
                                        (wa.position.x, wa.position.y, wa.size.width as i32, wa.size.height as i32)
                                    }).collect();
                                    let visible = sprite_rect()
                                        .lock()
                                        .map(|r| *r)
                                        .unwrap_or((0.0, 0.0, 0.0, 0.0));
                                    let fixed = geometry::keep_visible_on_screen((p.x, p.y), (size.width as i32, size.height as i32), visible, &areas);
                                    if fixed != (p.x, p.y) {
                                        dlog(&format!("pet off screen at ({},{}) -> ({},{})", p.x, p.y, fixed.0, fixed.1));
                                        let _ = win.set_position(PhysicalPosition::new(fixed.0, fixed.1));
                                        p.x = fixed.0;
                                        p.y = fixed.1;
                                    }
                                }
                            }
                            if last_saved != Some((p.x, p.y)) {
                                write_pos(p.x, p.y);
                                last_saved = Some((p.x, p.y));
                            }
                        }
                    }
                }
            });

            // Tray menu , the pet window is frameless, so this is how you reach
            // Settings or quit the app. Labels start in the saved language; the
            // Settings switcher re-labels them live via the `set_lang` command.
            let (p_lbl, ss_lbl, s_lbl, u_lbl, q_lbl) = tray_labels(&read_lang());
            let pet_visible = dirs::config_dir()
                .map(|d| d.join("AgentPet").join("petvisible"))
                .and_then(|p| std::fs::read_to_string(p).ok())
                .map(|s| s.trim() != "0")
                .unwrap_or(true);
            let show_pet_i = tauri::menu::CheckMenuItem::with_id(
                app, "show_pet", p_lbl, true, pet_visible, None::<&str>)?;
            // Linux appindicator never fires tray left-click, so the popover
            // (agents list, Clear all, size) needs a menu entry to be reachable.
            let sessions_i = MenuItem::with_id(app, "sessions", ss_lbl, true, None::<&str>)?;
            let settings_i = MenuItem::with_id(app, "settings", s_lbl, true, None::<&str>)?;
            let updates_i = MenuItem::with_id(app, "check_updates", u_lbl, true, None::<&str>)?;
            let quit_i = MenuItem::with_id(app, "quit", q_lbl, true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&show_pet_i, &sessions_i, &settings_i, &updates_i, &quit_i])?;
            let mut tray = TrayIconBuilder::new()
                .tooltip("AgentPet")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_tray_icon_event(|tray, event| {
                    // Left-click on the tray icon opens the quick popover (agents,
                    // show pet, size); right-clicking the pet opens its stats card.
                    if let tauri::tray::TrayIconEvent::Click {
                        button: tauri::tray::MouseButton::Left,
                        button_state: tauri::tray::MouseButtonState::Up,
                        ..
                    } = event
                    {
                        // Window creation must not run on the event-loop callback.
                        let app = tray.app_handle().clone();
                        std::thread::spawn(move || show_popover(&app));
                    }
                })
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "show_pet" => {
                        let now_visible = app
                            .get_webview_window("pet")
                            .and_then(|w| w.is_visible().ok())
                            .unwrap_or(true);
                        set_pet_visible(app.clone(), !now_visible);
                    }
                    "sessions" => {
                        // Window creation must not run on the menu callback.
                        let app = app.clone();
                        std::thread::spawn(move || show_popover(&app));
                    }
                    "settings" => open_settings_impl(app.clone()),
                    "check_updates" => {
                        // The updater plugin is driven from JS; the pet window is
                        // always alive (hidden, never closed) so it receives this
                        // and runs check()/downloadAndInstall() with notification
                        // feedback. Gives Linux (appindicator has no tray-click)
                        // and Windows a reliable Updates entry point.
                        if let Some(win) = app.get_webview_window("pet") {
                            let _ = win.emit("check-updates", ());
                        }
                    }
                    "quit" => app.exit(0),
                    _ => {}
                });
            if let Some(icon) = app.default_window_icon() {
                tray = tray.icon(icon.clone());
            }
            let tray = tray.build(app)?;
            app.manage(Mutex::new(TrayItems {
                show_pet: show_pet_i.clone(),
                sessions: sessions_i.clone(),
                settings: settings_i.clone(),
                updates: updates_i.clone(),
                quit: quit_i.clone(),
                tray,
            }));
            if !pet_visible {
                if let Some(win) = app.get_webview_window("pet") {
                    let _ = win.hide();
                }
            }

            dlog("setup complete, tray + loop running");
            // First run: open Settings with the welcome overlay so the user knows
            // to pick a pet and connect an agent (a port of the macOS onboarding).
            let marker = dirs::config_dir().map(|d| d.join("AgentPet").join(".onboarded"));
            if let Some(m) = marker {
                if !m.exists() {
                    let h = app.handle().clone();
                    std::thread::spawn(move || {
                        let _ = WebviewWindowBuilder::new(
                            &h, "settings", WebviewUrl::App("settings.html?onboarding=1".into()))
                            .title("AgentPet")
                            .inner_size(640.0, 620.0)
                            .resizable(false)
                            .build();
                    });
                    if let Some(parent) = m.parent() {
                        let _ = std::fs::create_dir_all(parent);
                    }
                    let _ = std::fs::write(&m, "1");
                }
            }
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running AgentPet");
}
