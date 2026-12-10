import assert from "node:assert/strict";
import test from "node:test";
import {
  MAX_LINE_LENGTH,
  MAX_LINES_PER_CATEGORY,
  MAX_SOUND_BYTES,
  MAX_TAP_TIERS,
  clearPackCache,
  isSafeRelativeSoundPath,
  loadPackExtras,
  parsePetPackManifest,
  resolveLines,
  resolveSafeRemoteSoundUrl,
  resolveSoundData,
  resolveTapReactionLines,
  sanitizePlainText,
} from "../src/pack.ts";

// Run with Node 22.18+ (native TypeScript stripping):
//   node --test --test-timeout=15000 scripts/pack.test.mjs

test("optional fields omitted yield empty extras", () => {
  const parsed = parsePetPackManifest({ id: "cat", displayName: "Cat", spritesheetPath: "sheet.png" });
  assert.deepEqual(parsed, { messages: {}, tapReactions: [], rawSounds: {} });
});

test("plain-text sanitization strips control chars and enforces length/count/tier caps", () => {
  assert.equal(sanitizePlainText("  Hello\nworld\t!\u0007  "), "Hello world !");
  assert.equal(sanitizePlainText("   \r\n "), null);

  const longLine = "a".repeat(200);
  const many = Array.from({ length: 30 }, (_, i) => `Line ${i + 1}`);
  const parsed = parsePetPackManifest({
    messages: {
      done: ["  Hi\nthere ", " ", longLine],
      idle: many,
      unknownKey: ["Ignored"],
    },
    tapReactions: [["Tier 1\nline"], ["Tier 2"], ["Tier 3"], ["Tier 4 ignored"]],
  });

  assert.deepEqual(parsed.messages.done, ["Hi there", "a".repeat(MAX_LINE_LENGTH)]);
  assert.equal(parsed.messages.idle.length, MAX_LINES_PER_CATEGORY);
  assert.equal(parsed.messages.unknownKey, undefined);
  assert.equal(parsed.tapReactions.length, MAX_TAP_TIERS);
  assert.deepEqual(parsed.tapReactions[0], ["Tier 1 line"]);
});

test("sound relative path validation accepts allowed formats and blocks traversal/unsafe paths", () => {
  for (const ext of ["m4a", "mp3", "wav", "aiff", "WAV"]) {
    assert.equal(isSafeRelativeSoundPath(`sounds/clip.${ext}`), true);
  }
  for (const bad of [
    "",
    "   ",
    "../secret.wav",
    "sounds/../../secret.mp3",
    "/etc/passwd.wav",
    "~/clip.m4a",
    "C:\\clip.wav",
    "sounds\\clip.wav",
    "https://evil.example/a.mp3",
    "sounds/clip.ogg",
    "sounds/script.sh",
    "sounds/noext",
    "sounds/./clip.wav",
    "sounds//clip.wav",
    "sounds/clip\0.wav",
  ]) {
    assert.equal(isSafeRelativeSoundPath(bad), false, `expected reject: ${bad}`);
  }
});

test("remote sound URL stays inside pet.json directory and origin", () => {
  const manifest = "https://pets.example.com/packs/cat/pet.json";
  assert.equal(
    resolveSafeRemoteSoundUrl("sounds/done.m4a", manifest),
    "https://pets.example.com/packs/cat/sounds/done.m4a",
  );
  assert.equal(resolveSafeRemoteSoundUrl("../other/done.m4a", manifest), null);
  assert.equal(resolveSafeRemoteSoundUrl("https://evil.com/done.m4a", manifest), null);
  assert.equal(resolveSafeRemoteSoundUrl("sounds/done.ogg", manifest), null);
});

test("fallback precedence: user setting -> pet pack -> built-in default", () => {
  assert.deepEqual(resolveLines(["User"], ["Pack"], ["Default"]), ["User"]);
  assert.deepEqual(resolveLines(["   "], ["Pack"], ["Default"]), ["Pack"]);
  assert.deepEqual(resolveLines(null, [], ["Default"]), ["Default"]);

  const builtInTiers = [["B0"], ["B1"], ["B2"]];
  assert.deepEqual(resolveTapReactionLines(2, [["P0"]], builtInTiers), ["P0"]);
  assert.deepEqual(resolveTapReactionLines(1, [["P0"], ["P1"]], builtInTiers), ["P1"]);
  assert.deepEqual(resolveTapReactionLines(1, null, builtInTiers), ["B1"]);

  assert.equal(resolveSoundData("data:audio/wav;base64,USER", "data:audio/mp4;base64,PACK"), "data:audio/wav;base64,USER");
  assert.equal(resolveSoundData("", "data:audio/mp4;base64,PACK"), "data:audio/mp4;base64,PACK");
  assert.equal(resolveSoundData(null, undefined), null);
});

test("loadPackExtras caps remote sound downloads at 1 MB and prefers local Rust pack", async () => {
  clearPackCache();

  // Local pack via Rust invoke wins over remote fetch.
  const localPack = await loadPackExtras("local-cat", "https://pets.example.com/packs/cat/pet.json", {
    invoke: async () => ({
      messages: { done: ["Local done"] },
      tapReactions: [["Local tap"]],
      sounds: { done: "data:audio/wav;base64,UklGRg==" },
    }),
    fetch: async () => { throw new Error("should not fetch when local pack exists"); },
  });
  assert.deepEqual(localPack.messages.done, ["Local done"]);
  assert.equal(localPack.sounds.done, "data:audio/wav;base64,UklGRg==");

  // Remote pack: small valid sound passes; >1 MB sound is dropped.
  clearPackCache();
  const remotePack = await loadPackExtras("remote-cat", "https://pets.example.com/packs/cat/pet.json", {
    invoke: async () => null,
    fetch: async (url) => {
      const s = String(url);
      if (s.endsWith("pet.json")) {
        return new Response(JSON.stringify({
          messages: { done: ["Remote done"] },
          sounds: { done: "sounds/ok.wav", waiting: "sounds/huge.wav" },
        }), { status: 200 });
      }
      if (s.endsWith("ok.wav")) {
        return new Response(new Uint8Array([82, 73, 70, 70]), { status: 200 });
      }
      if (s.endsWith("huge.wav")) {
        return new Response(new Uint8Array(MAX_SOUND_BYTES + 1), { status: 200 });
      }
      return new Response(null, { status: 404 });
    },
  });
  assert.deepEqual(remotePack.messages.done, ["Remote done"]);
  assert.equal(remotePack.sounds.done, "data:audio/wav;base64,UklGRg==");
  assert.equal(remotePack.sounds.waiting, undefined);
});
