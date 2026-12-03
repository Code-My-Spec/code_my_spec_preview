// Boots the app's BEAM in this tab, then shows the app in a full-page iframe.
// The Service Worker sends the iframe's requests here, and this page passes
// them to the app's endpoint (PhoenixBrowser.Handler) and returns the reply.
import { Popcorn } from "/__popcorn/index.mjs";
import "/__pg.js";

const boot = document.getElementById("boot");
const frame = document.getElementById("app");

function fail(title, error) {
  console.error(error);
  boot.classList.add("failed");
  document.getElementById("boot-title").textContent = title;
  document.getElementById("boot-detail").textContent = String(error?.message ?? error);
}

if (!window.crossOriginIsolated) {
  fail("This page must be served with COOP/COEP headers.", "crossOriginIsolated is false");
  throw new Error("not cross-origin isolated");
}

let popcorn;

navigator.serviceWorker.onmessage = async (event) => {
  const port = event.ports[0];
  // The Service Worker asking which page runs the BEAM (see __sw.js).
  if (event.data?.type === "phoenix_browser:host?") return port.postMessage(true);
  if (event.data?.type !== "phoenix_browser:request") return;
  try {
    const reply = await popcorn.call("phoenix_browser", event.data.request, { timeoutMs: 120_000 });
    port.postMessage({ ok: true, reply });
  } catch (error) {
    console.error("[phoenix_browser]", error);
    port.postMessage({ ok: false, error: String(error?.message ?? error) });
  }
};

try {
  const [, instance] = await Promise.all([
    navigator.serviceWorker.register("/__sw.js", { scope: "/" }).then(() => navigator.serviceWorker.ready),
    // The runtime is tens of MB: a cold first load needs far more than the 10 s default.
    Popcorn.init({ timeoutsMs: { boot: 300_000, appStartup: 120_000 } }),
  ]);
  popcorn = instance;
} catch (error) {
  fail("The app couldn't start.", error);
  throw error;
}

// Keep the address bar in step with the app, so reloads and shared links work.
function syncUrl() {
  try {
    const loc = frame.contentWindow.location;
    const url = loc.pathname + loc.search + loc.hash;
    if (url !== location.pathname + location.search + location.hash) history.replaceState(null, "", url);
    if (frame.contentDocument?.title) document.title = frame.contentDocument.title;
  } catch {}
}

frame.addEventListener("load", () => {
  boot.style.display = "none";
  frame.style.display = "block";
  syncUrl();
});
setInterval(syncUrl, 300);

frame.src = location.pathname + location.search + location.hash;
