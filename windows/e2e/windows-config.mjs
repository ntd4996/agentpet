// Prints a Tauri config override for the Windows test build: the shipped config
// plus a DevTools port on the pet window, so e2e/permission.mjs can read the page.
import { readFileSync } from "node:fs";

const { app } = JSON.parse(readFileSync(new URL("../src-tauri/tauri.conf.json", import.meta.url), "utf8"));
const [pet, ...others] = app.windows;
// Setting this replaces Tauri's own default flags, so they are repeated here.
pet.additionalBrowserArgs =
  "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection --remote-debugging-port=9222";
console.log(JSON.stringify({ app: { windows: [pet, ...others] } }));
