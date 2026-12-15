// Optional per-pet personality and alert audio loaded from `pet.json`,
// matching the macOS `PetPackExtras` schema, caps, and precedence:
//   user setting -> active pet pack -> built-in default.

export const ALLOWED_SOUND_EXTS = new Set(["m4a", "mp3", "wav", "aiff"]);
export const MAX_SOUND_BYTES = 1_048_576; // 1 MB per clip
export const MAX_LINES_PER_CATEGORY = 20;
export const MAX_LINE_LENGTH = 120;
export const MAX_TAP_TIERS = 3;
export const SUPPORTED_MESSAGE_KEYS = new Set(["working", "waiting", "done", "celebrate", "idle", "break"]);

export const DEFAULT_TAP_REACTIONS: string[][] = [
  ["Hehe~", "That tickles!", "Hi there! 👋", "Oh! Hello~", "*purrs*", "Nyaa~"],
  ["I love you! 💕", "More pets please!", "Best human ever!", "So happy~ ✨"],
  ["MAXIMUM LOVE! 💖", "Can't stop smiling! 🥰", "I'm gonna melt~"],
];

export interface PetPackSounds {
  done?: string;
  waiting?: string;
}

export interface PetPackExtras {
  messages: Record<string, string[]>;
  tapReactions: string[][];
  /// Data URLs (`data:audio/...;base64,...`) already validated for size/type/path.
  sounds: PetPackSounds;
}

export const EMPTY_PACK_EXTRAS: PetPackExtras = {
  messages: {},
  tapReactions: [],
  sounds: {},
};

/// Sanitizes a single bubble or tap reaction line to plain text:
/// collapses line/tab separators into spaces, strips control, bidi override,
/// and zero-width characters, trims, and caps length at `MAX_LINE_LENGTH`.
export function sanitizePlainText(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  let out = "";
  let lastSpace = false;
  for (const ch of raw) {
    const code = ch.codePointAt(0) ?? 0;
    if (ch === "\n" || ch === "\r" || ch === "\t" || code === 0x2028 || code === 0x2029) {
      if (!lastSpace) { out += " "; lastSpace = true; }
      continue;
    }
    if (
      code < 0x20 ||
      code === 0x7f ||
      (code >= 0x80 && code <= 0x9f) ||
      code === 0x061c ||
      (code >= 0x200b && code <= 0x200f) ||
      (code >= 0x202a && code <= 0x202e) ||
      code === 0x2060 ||
      (code >= 0x2066 && code <= 0x2069) ||
      code === 0xfeff
    ) {
      continue;
    }
    if (ch === " ") {
      if (!lastSpace) { out += " "; lastSpace = true; }
    } else {
      out += ch;
      lastSpace = false;
    }
  }
  const trimmed = out.trim();
  if (!trimmed) return null;
  const chars = [...trimmed];
  const capped = chars.length > MAX_LINE_LENGTH ? chars.slice(0, MAX_LINE_LENGTH).join("").trim() : trimmed;
  return capped || null;
}

export function sanitizeLines(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  for (const item of raw) {
    if (out.length >= MAX_LINES_PER_CATEGORY) break;
    const clean = sanitizePlainText(item);
    if (clean) out.push(clean);
  }
  return out;
}

/// Validates that a declared sound path is a safe relative path with an allowed
/// audio extension (`m4a`, `mp3`, `wav`, `aiff`) and no traversal, colons (URL
/// schemes, drive prefixes, or NTFS alternate data streams), or control chars.
export function isSafeRelativeSoundPath(raw: unknown): boolean {
  if (typeof raw !== "string") return false;
  const s = raw.trim();
  if (!s || s.includes("\0") || s.includes("\\") || s.includes(":") || s.startsWith("/") || s.startsWith("~")) {
    return false;
  }
  for (const ch of s) {
    const code = ch.codePointAt(0) ?? 0;
    if (code < 0x20 || code === 0x7f || (code >= 0x80 && code <= 0x9f)) return false;
  }
  const segs = s.split("/");
  if (!segs.length) return false;
  for (const seg of segs) {
    if (!seg || seg === "." || seg === "..") return false;
  }
  const dot = s.lastIndexOf(".");
  if (dot < 0) return false;
  const ext = s.slice(dot + 1).toLowerCase();
  return ALLOWED_SOUND_EXTS.has(ext);
}

function audioMimeForPath(path: string): string | null {
  const dot = path.lastIndexOf(".");
  if (dot < 0) return null;
  switch (path.slice(dot + 1).toLowerCase()) {
    case "m4a": return "audio/mp4";
    case "mp3": return "audio/mpeg";
    case "wav": return "audio/wav";
    case "aiff": return "audio/aiff";
    default: return null;
  }
}

/// Resolves a relative sound path against a remote `petJsonUrl`, rejecting any
/// path that escapes the pet.json parent directory, crosses origins, or has a
/// disallowed extension.
export function resolveSafeRemoteSoundUrl(relPath: unknown, petJsonUrl: string): string | null {
  if (!isSafeRelativeSoundPath(relPath)) return null;
  try {
    const manifestUrl = new URL(petJsonUrl);
    if (manifestUrl.protocol !== "https:" && manifestUrl.protocol !== "http:") return null;
    const baseDir = manifestUrl.pathname.replace(/[^/]*$/, "");
    const resolved = new URL((relPath as string).trim(), manifestUrl);
    if (resolved.origin !== manifestUrl.origin) return null;
    if (!resolved.pathname.startsWith(baseDir)) return null;
    if (!audioMimeForPath(resolved.pathname)) return null;
    return resolved.toString();
  } catch {
    return null;
  }
}

/// Parses optional `messages`, `tapReactions`, and raw relative `sounds` paths
/// from a decoded `pet.json` object.
export function parsePetPackManifest(raw: unknown): {
  messages: Record<string, string[]>;
  tapReactions: string[][];
  rawSounds: { done?: string; waiting?: string };
} {
  const messages: Record<string, string[]> = {};
  const tapReactions: string[][] = [];
  const rawSounds: { done?: string; waiting?: string } = {};
  if (!raw || typeof raw !== "object") return { messages, tapReactions, rawSounds };

  const obj = raw as Record<string, unknown>;
  if (obj.messages && typeof obj.messages === "object" && !Array.isArray(obj.messages)) {
    for (const [k, v] of Object.entries(obj.messages as Record<string, unknown>)) {
      if (!SUPPORTED_MESSAGE_KEYS.has(k)) continue;
      const lines = sanitizeLines(v);
      if (lines.length) messages[k] = lines;
    }
  }

  if (Array.isArray(obj.tapReactions)) {
    for (const tier of obj.tapReactions.slice(0, MAX_TAP_TIERS)) {
      const lines = sanitizeLines(tier);
      if (lines.length) tapReactions.push(lines);
    }
  }

  if (obj.sounds && typeof obj.sounds === "object" && !Array.isArray(obj.sounds)) {
    const s = obj.sounds as Record<string, unknown>;
    if (isSafeRelativeSoundPath(s.done)) rawSounds.done = (s.done as string).trim();
    if (isSafeRelativeSoundPath(s.waiting)) rawSounds.waiting = (s.waiting as string).trim();
  }

  return { messages, tapReactions, rawSounds };
}

// ---- Fallback Precedence (User setting -> Pet pack -> Built-in default) -----

function nonEmpty(lines: string[] | null | undefined): string[] | null {
  if (!lines || !lines.length) return null;
  const filtered = lines.map((s) => s.trim()).filter(Boolean);
  return filtered.length ? filtered : null;
}

export function resolveLines(
  userCustom: string[] | null | undefined,
  packLines: string[] | null | undefined,
  builtIn: string[],
): string[] {
  return nonEmpty(userCustom) ?? nonEmpty(packLines) ?? builtIn;
}

export function resolveTapReactionLines(
  tier: number,
  packTiers: string[][] | null | undefined,
  builtInTiers: string[][] = DEFAULT_TAP_REACTIONS,
): string[] {
  const t = Math.max(0, tier);
  if (packTiers && packTiers.length) {
    const idx = Math.min(t, packTiers.length - 1);
    const lines = nonEmpty(packTiers[idx]);
    if (lines) return lines;
  }
  if (!builtInTiers.length) return [];
  return builtInTiers[Math.min(t, builtInTiers.length - 1)] ?? [];
}

/// Returns true when pointer movement in screen coordinates stayed within the
/// tap threshold (distinguishing a tap from a window drag where clientX/clientY
/// barely change because the window moves under the cursor).
export function isTapWithinThreshold(
  start: { x: number; y: number },
  end: { x: number; y: number },
  threshold = 5,
): boolean {
  return Math.abs(end.x - start.x) <= threshold && Math.abs(end.y - start.y) <= threshold;
}

/// Resolves effective alert audio data URL:
/// user custom upload -> pet pack sound -> null (caller uses built-in sound).
export function resolveSoundData(
  userCustomData: string | null | undefined,
  packSoundData: string | null | undefined,
): string | null {
  if (userCustomData && userCustomData.trim()) return userCustomData;
  if (packSoundData && packSoundData.trim()) return packSoundData;
  return null;
}

/// Plays a clip and calls `fallback` when the webview rejects it. `play()` reports a
/// corrupt or unsupported clip (e.g. AIFF in WebView2) asynchronously, so a plain
/// try/catch would leave the alert silent.
export function playClip(
  data: string,
  fallback: () => void,
  createAudio: (src: string) => { play(): Promise<void> | void } = (src) => new Audio(src),
) {
  try {
    const p = createAudio(data).play();
    if (p && typeof p.catch === "function") p.catch(() => fallback());
  } catch {
    fallback();
  }
}

// ---- Runtime Loader + In-Memory Cache (never written to localStorage) -------

const packCache = new Map<string, PetPackExtras>();

export function getCachedPackExtras(slug: string | null | undefined): PetPackExtras | null {
  if (!slug) return null;
  return packCache.get(slug) ?? null;
}

function bytesToBase64(bytes: Uint8Array): string {
  let bin = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

async function readBodyCapped(resp: Response, maxBytes: number): Promise<Uint8Array | null> {
  if (!resp.body || typeof resp.body.getReader !== "function") {
    const buf = await resp.arrayBuffer();
    if (!buf.byteLength || buf.byteLength > maxBytes) return null;
    return new Uint8Array(buf);
  }
  const reader = resp.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || !value.byteLength) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  if (!total) return null;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out;
}

async function fetchCappedSoundDataUrl(url: string, fetchFn: typeof fetch): Promise<string | undefined> {
  const mime = audioMimeForPath(new URL(url).pathname);
  if (!mime) return undefined;
  try {
    const signal = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function"
      ? AbortSignal.timeout(5000)
      : undefined;
    const resp = await fetchFn(url, signal ? { signal } : undefined);
    if (!resp.ok) return undefined;
    const cl = parseInt(resp.headers.get("content-length") || "", 10);
    if (Number.isFinite(cl) && cl > MAX_SOUND_BYTES) {
      await resp.body?.cancel().catch(() => {});
      return undefined;
    }
    const bytes = await readBodyCapped(resp, MAX_SOUND_BYTES);
    if (!bytes) return undefined;
    return `data:${mime};base64,${bytesToBase64(bytes)}`;
  } catch {
    return undefined;
  }
}

export interface LoadPackDeps {
  invoke?: (cmd: string, args?: Record<string, unknown>) => Promise<unknown>;
  fetch?: typeof fetch;
}

/// Loads optional `messages`, `tapReactions`, and `sounds` for a pet slug.
/// Checks local `~/.agentpet/pets/<slug>/pet.json` via Rust first (with full
/// symlink & size validation), then falls back to `petJsonUrl` if available.
/// Network failures are intentionally NOT cached so retries succeed once online.
export async function loadPackExtras(
  slug: string | null | undefined,
  petJsonUrl?: string,
  deps: LoadPackDeps = {},
): Promise<PetPackExtras> {
  if (!slug) return EMPTY_PACK_EXTRAS;
  const cached = packCache.get(slug);
  if (cached) return cached;

  // 1. Local disk pack (~/.agentpet/pets/<slug>/pet.json) via Rust command.
  const invokeFn = deps.invoke ?? (globalThis as any).__TAURI__?.core?.invoke;
  if (typeof invokeFn === "function") {
    try {
      const local = (await invokeFn("load_local_pet_pack", { slug })) as PetPackExtras | null;
      if (local && typeof local === "object") {
        const result: PetPackExtras = {
          messages: local.messages ?? {},
          tapReactions: Array.isArray(local.tapReactions) ? local.tapReactions : [],
          sounds: local.sounds ?? {},
        };
        packCache.set(slug, result);
        return result;
      }
    } catch {}
  }

  // 2. Remote gallery pack manifest (`petJsonUrl`).
  const fetchFn = deps.fetch ?? globalThis.fetch;
  if (petJsonUrl && typeof fetchFn === "function") {
    try {
      const signal = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function"
        ? AbortSignal.timeout(5000)
        : undefined;
      const resp = await fetchFn(petJsonUrl, signal ? { signal } : undefined);
      if (resp.ok) {
        const parsed = parsePetPackManifest(await resp.json());
        const sounds: PetPackSounds = {};
        for (const ev of ["done", "waiting"] as const) {
          const rel = parsed.rawSounds[ev];
          if (!rel) continue;
          const soundUrl = resolveSafeRemoteSoundUrl(rel, petJsonUrl);
          if (soundUrl) {
            const dataUrl = await fetchCappedSoundDataUrl(soundUrl, fetchFn);
            if (dataUrl) sounds[ev] = dataUrl;
          }
        }
        const result: PetPackExtras = {
          messages: parsed.messages,
          tapReactions: parsed.tapReactions,
          sounds,
        };
        packCache.set(slug, result);
        return result;
      }
    } catch {}
  }

  return EMPTY_PACK_EXTRAS;
}

export function clearPackCache(slug?: string) {
  if (slug) packCache.delete(slug);
  else packCache.clear();
}
