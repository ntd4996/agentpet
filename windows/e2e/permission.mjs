// End-to-end check of "answer permission prompts from the pet" on a real
// Windows or Linux desktop: the release app, the hook command it installs, and
// real mouse input (so the window's click-through region is covered too).
//
//   node e2e/permission.mjs <path to the built agentpet binary>
//
// It writes to ~/.claude and ~/.agentpet, so it only runs on CI machines.
// Linux needs tauri-driver, WebKitWebDriver, xdotool and import on PATH.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

if (!process.env.CI) throw new Error("this script changes the home directory: CI only");
const WIN = process.platform === "win32";
const app = resolve(process.argv[2]);
const shots = resolve("e2e/screenshots");
mkdirSync(shots, { recursive: true });

// Skip the first-run window: it would open on top of the pet.
const config = WIN ? process.env.APPDATA : process.env.XDG_CONFIG_HOME || join(homedir(), ".config");
mkdirSync(join(config, "AgentPet"), { recursive: true });
writeFileSync(join(config, "AgentPet", ".onboarded"), "1");

// ----- talking to the page -----------------------------------------------------
// Linux: WebKitWebDriver through tauri-driver. Windows: WebView2's own DevTools
// port (msedgedriver hangs when it has to start the app itself).

const DRIVER = "http://127.0.0.1:4444";
let driver = null; // tauri-driver or, on Windows, the app
let session = "";
let cdp = null;

async function wd(method, path, body) {
  const res = await fetch(DRIVER + path, {
    method,
    headers: { "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(60_000),
  });
  const { value } = await res.json();
  if (!res.ok) throw new Error(`${method} ${path}: ${JSON.stringify(value)}`);
  return value;
}

/// Runs a function body in the pet window; it may return a promise.
async function js(body, ...args) {
  if (!WIN) {
    const out = await wd("POST", `/session/${session}/execute/async`, {
      script: `const done = arguments[1];
        (async () => (function () { ${body} }).apply(null, arguments[0]))()
          .then((v) => done({ ok: v ?? null }), (e) => done({ error: String(e) }));`,
      args: [args],
    });
    if (out.error) throw new Error(out.error);
    return out.ok;
  }
  const { result, exceptionDetails } = await cdp("Runtime.evaluate", {
    expression: `(async () => (function () { ${body} }).apply(null, ${JSON.stringify(args)}))()`,
    awaitPromise: true, returnByValue: true,
  });
  if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
  return result.value ?? null;
}
const invoke = (cmd, args = {}) => js("return window.__TAURI__.core.invoke(arguments[0], arguments[1])", cmd, args);

async function until(what, check, ms = 15_000) {
  const end = Date.now() + ms;
  for (;;) {
    const v = await check();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(100);
  }
}

async function openApp() {
  if (WIN) {
    driver = spawn(app, [], {
      stdio: "inherit",
      env: { ...process.env, WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS: "--remote-debugging-port=9222" },
    });
    const page = await until("the pet window", async () => {
      assert.equal(driver.exitCode, null, "the app exited");
      const list = await fetch("http://127.0.0.1:9222/json").then((r) => r.json(), () => []);
      return list.find((t) => t.type === "page" && /\/(index\.html)?$/.test(new URL(t.url).pathname));
    }, 60_000);
    const socket = new WebSocket(page.webSocketDebuggerUrl);
    await new Promise((ok, fail) => { socket.onopen = ok; socket.onerror = fail; });
    const waiting = new Map();
    socket.onmessage = (e) => {
      const m = JSON.parse(e.data);
      waiting.get(m.id)?.(m);
      waiting.delete(m.id);
    };
    let id = 0;
    cdp = async (method, params) => {
      const n = ++id;
      const reply = new Promise((ok) => waiting.set(n, ok));
      socket.send(JSON.stringify({ id: n, method, params }));
      const m = await Promise.race([reply, sleep(30_000, { error: { message: "no answer" } }, { ref: false })]);
      if (m.error) throw new Error(`${method}: ${m.error.message}`);
      return m.result;
    };
  } else {
    driver = spawn("tauri-driver", [], { stdio: "inherit" });
    await until("tauri-driver", () => fetch(`${DRIVER}/status`).then(() => true, () => false));
    const made = await wd("POST", "/session", {
      capabilities: { alwaysMatch: { "tauri:options": { application: app } } },
    });
    session = made.sessionId;
  }
  await until("the pet page", () => js("return !!document.getElementById('bubble') && !!window.__TAURI__"), 30_000);
}

async function closeApp() {
  if (WIN) driver.kill();
  else await wd("DELETE", `/session/${session}`);
}

// ----- real mouse and screenshots ----------------------------------------------

const USER32 = `Add-Type -Namespace W -Name U -MemberDefinition '
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint f, int x, int y, int d, int e);';`;
const powershell = (script) =>
  execFileSync("powershell", ["-NoProfile", "-NonInteractive", "-Command", script], { stdio: ["ignore", "pipe", "inherit"] });

/// Moves the pointer there and waits: the app polls the pointer to decide
/// whether its window takes clicks.
function mouse(x, y, action) {
  if (WIN) {
    const act = action === "click"
      ? "[W.U]::mouse_event(2,0,0,0,0); Start-Sleep -Milliseconds 60; [W.U]::mouse_event(4,0,0,0,0)"
      : "1..40 | % { [W.U]::mouse_event(0x800,0,0,-120,0); Start-Sleep -Milliseconds 10 }";
    powershell(`${USER32} [void][W.U]::SetCursorPos(${x},${y}); Start-Sleep -Milliseconds 400; ${act}`);
  } else {
    const act = action === "click" ? ["click", "1"] : ["click", "--repeat", "40", "--delay", "10", "5"];
    execFileSync("xdotool", ["mousemove", x, y, "sleep", "0.4", ...act].map(String));
  }
}

function shot(name) {
  const file = join(shots, `${process.platform}-${name}.png`);
  if (WIN) {
    powershell(`Add-Type -AssemblyName System.Windows.Forms,System.Drawing;
      $b=[Windows.Forms.SystemInformation]::VirtualScreen; $i=New-Object Drawing.Bitmap $b.Width,$b.Height;
      [Drawing.Graphics]::FromImage($i).CopyFromScreen($b.Location,[Drawing.Point]::Empty,$b.Size); $i.Save('${file}')`);
  } else {
    execFileSync("import", ["-window", "root", file]);
  }
}

/// Screen position of the middle of the visible element whose text matches.
const locate = (selector, text = "") => js(`
  const el = [...document.querySelectorAll(arguments[0])].find((e) => e.offsetParent && e.textContent.includes(arguments[1]));
  if (!el) return null;
  const r = el.getBoundingClientRect(), d = devicePixelRatio;
  return { x: Math.round((screenX + r.left + r.width / 2) * d), y: Math.round((screenY + r.top + r.height / 2) * d), disabled: !!el.disabled };
`, selector, text);

async function point(selector, text) {
  let last = "";
  // The window follows the bubble's size: wait until the element stops moving.
  return until(`${selector} ${text ?? ""}`, async () => {
    const p = await locate(selector, text);
    const same = p && JSON.stringify(p) === last;
    last = JSON.stringify(p);
    return same && p;
  });
}
async function click(selector, text) {
  await sleep(800); // buttons ignore clicks right after they appear
  const p = await point(selector, text);
  assert.equal(p.disabled, false, `${selector} is disabled`);
  mouse(p.x, p.y, "click");
}
const cardShown = () => js("return !!document.querySelector('.ask')");

// ----- the hook, run the way Claude Code runs it --------------------------------

let command = "";
let count = 0;
function hook(event, tool_name, tool_input, session_id = `e2e-${++count}`) {
  // Claude Code uses Git Bash on Windows; plain "bash" there may be WSL.
  const shell = WIN ? "C:\\Program Files\\Git\\bin\\bash.exe" : "/bin/sh";
  const child = spawn(shell, ["-c", command], { stdio: ["pipe", "pipe", "inherit"] });
  const started = Date.now();
  let out = "";
  child.stdout.setEncoding("utf8").on("data", (d) => { out += d; });
  child.stdin.end(JSON.stringify({ hook_event_name: event, session_id, cwd: homedir(), tool_name, tool_input }));
  const done = new Promise((ok, fail) => {
    child.on("error", fail);
    child.on("close", (code) => ok({ code, out: out.trim(), ms: Date.now() - started }));
  });
  return { session_id, done };
}
const ask = (tool, input) => hook("PermissionRequest", tool, input);

async function finished(run, ms = 15_000) {
  const r = await Promise.race([run.done, sleep(ms, null)]);
  assert.ok(r, "the hook did not finish");
  assert.equal(r.code, 0);
  return r;
}
async function decision(run) {
  const { out } = await finished(run);
  assert.notEqual(out, "", "the hook printed no decision");
  return JSON.parse(out).hookSpecificOutput.decision;
}
async function noDecision(run) {
  assert.equal((await finished(run)).out, "");
}

async function step(name, body) {
  try {
    await body();
    console.log(`ok   ${name}`);
  } catch (e) {
    console.error(`FAIL ${name}`);
    try { shot("failure"); } catch { /* the original error matters more */ }
    throw e;
  }
}

// ----- checks ------------------------------------------------------------------

try {
  await step("the app opens", openApp);

  await step("the app installs a hook for PermissionRequest", async () => {
    await invoke("toggle_install", { kind: "claude" });
    const settings = JSON.parse(readFileSync(join(homedir(), ".claude", "settings.json"), "utf8"));
    command = settings.hooks.PermissionRequest[0].hooks[0].command;
    console.log(`     ${command}`);
  });

  await step("off by default: no card, no decision", async () => {
    assert.equal(await invoke("get_permission_gate"), false);
    await noDecision(ask("Bash", { command: "echo off" }));
    assert.equal(await cardShown(), false);
  });

  await step("turning it on writes the key and the tool list", async () => {
    await invoke("set_permission_gate", { on: true });
    assert.equal(await invoke("get_permission_gate"), true);
    assert.ok(existsSync(join(homedir(), ".agentpet", "gate-token")));
  });

  await step("a short command can be allowed", async () => {
    const run = ask("Bash", { command: "echo hello" });
    await until("the card", cardShown);
    await point(".ap-allow");
    shot("short");
    await click(".ap-allow");
    assert.deepEqual(await decision(run), { behavior: "allow" });
    await until("the card to go away", async () => !(await cardShown()));
  });

  await step("a file edit can be denied", async () => {
    const run = ask("Write", { file_path: join(homedir(), "a.txt"), content: "one" });
    await until("the card", cardShown);
    await click(".ap-deny");
    assert.equal((await decision(run)).behavior, "deny");
  });

  await step("a long command must be scrolled to the end", async () => {
    const run = ask("Bash", { command: Array.from({ length: 60 }, (_, i) => `echo line ${i}`).join("\n") });
    await until("the card", cardShown);
    assert.equal(await locate(".ap-allow"), null);
    await click(".ap-more");
    assert.equal((await point(".ap-allow")).disabled, true);
    shot("long");
    const text = await point(".ask-detail");
    mouse(text.x, text.y, "wheel");
    await until("Allow to be enabled", async () => (await locate(".ap-allow"))?.disabled === false);
    await click(".ap-allow");
    assert.equal((await decision(run)).behavior, "allow");
  });

  await step("a question is answered with the picked option", async () => {
    const questions = [{
      question: "Which colour, красный or 青?", header: "Colour", multiSelect: false,
      options: [{ label: "красный", description: "warm" }, { label: "青", description: "cold" }],
    }];
    const run = ask("AskUserQuestion", { questions });
    await until("the card", cardShown);
    await point(".ask-option", "青");
    shot("question");
    await click(".ask-option", "青");
    const d = await decision(run);
    assert.equal(d.behavior, "allow");
    assert.deepEqual(d.updatedInput, { questions, answers: { [questions[0].question]: "青" } });
  });

  await step("answering in the terminal takes the card away", async () => {
    const run = ask("Bash", { command: "echo terminal" });
    await until("the card", cardShown);
    await finished(hook("PreToolUse", "Bash", { command: "echo terminal" }, run.session_id));
    await noDecision(run);
    await until("the card to go away", async () => !(await cardShown()));
  });

  await step("closing the app leaves the prompt to the terminal", async () => {
    const run = ask("Bash", { command: "echo closing" });
    await until("the card", cardShown);
    await closeApp();
    await noDecision(run);
    const late = await (async () => { const r = ask("Bash", { command: "echo closed" }); await noDecision(r); return r.done; })();
    assert.ok(late.ms < 5_000, `took ${late.ms} ms`);
  });
} finally {
  driver?.kill();
}
