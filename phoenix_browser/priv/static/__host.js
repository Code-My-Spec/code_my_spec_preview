// Boots the app's BEAM in this tab, then shows the app in a full-page iframe.
// The Service Worker sends the iframe's requests here, and this page passes
// them to the app's endpoint (PhoenixBrowser.Handler) and returns the reply.
import { Popcorn } from "/__popcorn/index.mjs";
import "/__pg.js";
import "/__sync.js";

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

// WebSockets from the app frame (__ws.js), carried to PhoenixBrowser.WebSocket:
// the handshake is a request, then frames go to the connection's pid and
// come back as events. Sockets by id, each with the frame's callbacks.
const sockets = new Map();
let lastSocket = 0;

window.phoenixBrowserSocket = {
  open(url, protocols, callbacks) {
    const id = String(++lastSocket);
    const socket = { callbacks, pid: null, early: [] };
    sockets.set(id, socket);
    const key = btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(16))));
    const headers = [
      ["host", new URL(url).host],
      ["upgrade", "websocket"],
      ["connection", "Upgrade"],
      ["sec-websocket-version", "13"],
      ["sec-websocket-key", key],
      ...(protocols.length ? [["sec-websocket-protocol", protocols.join(", ")]] : []),
    ];
    popcorn
      .call("phoenix_browser", { method: "GET", url, headers, websocket: id }, { timeoutMs: 120_000 })
      .then((reply) => {
        if (!sockets.has(id)) return;
        if (!reply.websocket) throw new Error(`handshake answered ${reply.status}: ${new TextDecoder().decode(fromBase64(reply.body ?? ""))}`);
        socket.pid = reply.websocket;
        callbacks.open();
        for (const [op, data] of socket.early) callbacks.frame(op, data);
        socket.early = null;
      })
      .catch((error) => {
        console.error("[phoenix_browser] websocket", error);
        sockets.delete(id);
        callbacks.close(1006);
      });
    return id;
  },
  send(id, op, data) {
    const socket = sockets.get(id);
    if (socket?.pid) popcorn.send(socket.pid, { op, data }).catch((error) => console.error(error));
  },
  close(id) {
    const socket = sockets.get(id);
    sockets.delete(id);
    if (socket?.pid) popcorn.send(socket.pid, { op: "close" }).catch(() => {});
  },
};

function fromBase64(text) {
  if (Uint8Array.fromBase64) return Uint8Array.fromBase64(text);
  const binary = atob(text);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function fromBeam({ phoenix_browser_ws: id, op, data }) {
  const socket = sockets.get(id);
  if (!socket) return;
  if (op === "close") {
    sockets.delete(id);
    return socket.callbacks.close(data);
  }
  // Text and binary frames come base64-encoded (PhoenixBrowser.WebSocket).
  if (op === "text") data = new TextDecoder().decode(fromBase64(data));
  if (op === "binary") data = fromBase64(data);
  if (socket.early) socket.early.push([op, data]);
  else socket.callbacks.frame(op, data);
}

navigator.serviceWorker.onmessage = async (event) => {
  const port = event.ports[0];
  // The Service Worker asking which page runs the BEAM (see __sw.js).
  if (event.data?.type === "phoenix_browser:host?") return port.postMessage(true);
  if (event.data?.type !== "phoenix_browser:request") return;
  try {
    const reply = await popcorn.call("phoenix_browser", event.data.request, { timeoutMs: 120_000 });
    // The body comes base64-encoded (PhoenixBrowser.Handler).
    reply.body = fromBase64(reply.body);
    port.postMessage({ ok: true, reply }, [reply.body.buffer]);
  } catch (error) {
    console.error("[phoenix_browser]", error);
    port.postMessage({ ok: false, error: String(error?.message ?? error) });
  }
};

try {
  const [, instance] = await Promise.all([
    navigator.serviceWorker.register("/__sw.js", { scope: "/" }).then(() => navigator.serviceWorker.ready),
    // The runtime is tens of MB: a cold first load needs far more than the 10 s default.
    Popcorn.init({
      timeoutsMs: { boot: 300_000, appStartup: 120_000 },
      beam: {
        emulatorArgs: [
          // Popcorn's default: one scheduler of each kind.
          "-S", "1", "-SDcpu", "1", "-SDio", "1",
          // Never shrink a single-block carrier in place. Without mremap, ERTS
          // shrinks one by unmapping its tail; Emscripten's mmap can't unmap
          // part of a mapping, so the whole carrier is lost, uncounted by ERTS.
          // A long-lived LiveView process whose heap grew and shrank lost MBs
          // per render, until the tab ran out of memory. Upstream:
          // https://github.com/software-mansion/popcorn/issues/959
          // (These go straight to beam: `-M...`, not erl's `+M...`.)
          "-Mursbcst", "100",
        ],
      },
    }),
  ]);
  popcorn = instance;
  popcorn.onEvent((message) => message?.phoenix_browser_ws && fromBeam(message));
  // What other devices send goes to PhoenixBrowser.Sync.Carrier.
  window.PhoenixBrowserSync.listen((json) => popcorn.call("phoenix_browser_sync", { peer: json }).catch(() => {}));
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

// Swaps a new build into the running BEAM (PhoenixBrowser.HotReload), for
// /__preview/preview.js: `app` is the new build's app bundle. A LiveView page
// re-renders in place and keeps its state; any other page reloads in the
// frame, which is quick now that the BEAM is up. Throws if it can't, and the
// caller reloads the whole page.
window.phoenixBrowser = {
  async hotReload({ app }) {
    const response = await fetch(app);
    if (!response.ok) throw new Error(`app bundle: ${response.status}`);
    const tar = new Uint8Array(await response.arrayBuffer());
    const reply = await popcorn.call("phoenix_browser", { hot_reload: toBase64(tar) }, { timeoutMs: 60_000 });
    if (!reply.ok) throw new Error(reply.error);

    const doc = frame.contentDocument;
    const assets = reply.static ?? {};
    const scriptChanged = [...(doc?.querySelectorAll("script[src]") ?? [])].some((s) => moved(s.src, assets));
    if (doc?.querySelector("[data-phx-main]") && !scriptChanged) {
      for (const link of doc.querySelectorAll("link[rel=stylesheet]")) {
        if (moved(link.href, assets)) link.href = assets[logicalPath(link.href)];
      }
    } else {
      frame.contentWindow.location.reload();
    }
    return reply;
  },
};

// `assets` maps each stylesheet and script ("/assets/css/app.css") to its
// digested path in the new build: has this one's digest changed?
function moved(href, assets) {
  const url = new URL(href);
  const next = assets[logicalPath(href)];
  return Boolean(next) && next !== url.pathname + url.search;
}

function logicalPath(href) {
  return new URL(href).pathname.replace(/-[0-9a-f]{32}(?=\.(css|js)$)/, "");
}

function toBase64(bytes) {
  if (bytes.toBase64) return bytes.toBase64();
  let binary = "";
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

frame.addEventListener("load", () => {
  boot.style.display = "none";
  frame.style.display = "block";
  syncUrl();
});
setInterval(syncUrl, 300);

frame.src = location.pathname + location.search + location.hash;
