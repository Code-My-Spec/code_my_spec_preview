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
        if (!reply.websocket) throw new Error(`handshake answered ${reply.status}: ${reply.body}`);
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

function fromBeam({ phoenix_browser_ws: id, op, data }) {
  const socket = sockets.get(id);
  if (!socket) return;
  if (op === "close") {
    sockets.delete(id);
    return socket.callbacks.close(data);
  }
  if (op === "text" && typeof data !== "string") data = new TextDecoder().decode(data);
  if (op === "binary") data = Uint8Array.from(atob(data), (c) => c.charCodeAt(0));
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
  popcorn.onEvent((message) => message?.phoenix_browser_ws && fromBeam(message));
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
