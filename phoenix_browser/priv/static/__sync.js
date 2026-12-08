// Carries the app's data between this browser and the person's other devices,
// for PhoenixBrowser.Sync.Carrier (window.PhoenixBrowserSync).
//
// The build says where the sync platform is and which app this is
// (/__sync.json; without it nothing here does anything). The person signs in
// there once per device: the platform sends the browser back here with a
// token for their space in the URL's fragment, kept in localStorage. With it
// this page asks the platform how the app is hosted, joins the space's room
// on its relay, and opens WebRTC data channels to the other devices in it.
// The data itself goes over those channels, or to the platform's log or the
// app's own server through `post`.
const KEY = "phoenix_browser:sync";
const FRAME = 12_000;
const INFO_EVERY = 30_000;

const config = await fetch("/__sync.json")
  .then((r) => (r.ok ? r.json() : null))
  .then((c) => (c?.url && c?.app ? c : null))
  .catch(() => null);

// Back from signing in: #sync=<token>&space=<id>. Kept, and taken out of the
// address before the app sees it.
const arrived = new URLSearchParams(location.hash.slice(1));
if (config && arrived.get("sync") && arrived.get("space")) {
  localStorage.setItem(KEY, JSON.stringify({ token: arrived.get("sync"), space: arrived.get("space") }));
  history.replaceState(null, "", location.pathname + location.search);
}

let session = JSON.parse(localStorage.getItem(KEY) || "null");
let info = null;
let infoAt = 0;
let mesh = null;
let deliver = () => {};
let waiting = false;
let showing;

function show() {
  const frame = document.getElementById("app");
  const doc = frame.contentDocument;
  if (!doc || doc.readyState !== "complete") return (showing = setTimeout(show, 250));
  const active = doc.activeElement;
  if (active && /^(INPUT|TEXTAREA|SELECT)$/.test(active.tagName)) waiting = true;
  else frame.contentWindow.location.reload();
  paint();
}

const signOut = () => {
  localStorage.removeItem(KEY);
  session = info = null;
  mesh?.close();
  mesh = null;
  paint();
};

const api = (path, init = {}) =>
  fetch(`${config.url}/space/${session.space}${path}`, {
    ...init,
    headers: { authorization: `Bearer ${session.token}`, ...(init.body ? { "content-type": "application/json" } : {}) },
  });

// How the app is hosted, asked again every so often: the platform can change it.
async function refresh() {
  if (!config || !session) return null;
  if (info && Date.now() - infoAt < INFO_EVERY) return { ...info, now: null };
  try {
    const res = await api("");
    if (res.status === 401 || res.status === 403) return signOut(), null;
    if (!res.ok) return info && { ...info, now: null };
    info = await res.json();
    infoAt = Date.now();
    mesh ||= openMesh();
    return info;
  } catch {
    // Offline: carry on with what was last known.
    return info && { ...info, now: null };
  }
}

// A Phoenix channel, by hand: this page has no phoenix.js.
function channel(topic, { joined, event }) {
  let ws, ref = 0, joinRef, beat, closed = false;
  const open = () => {
    const url = config.url.replace(/^http/, "ws") + "/peers/websocket?vsn=2.0.0&token=" + encodeURIComponent(info.peers_token);
    ws = new WebSocket(url);
    ws.onopen = () => {
      joinRef = String(++ref);
      ws.send(JSON.stringify([joinRef, joinRef, topic, "phx_join", {}]));
      beat = setInterval(() => ws.readyState === 1 && ws.send(JSON.stringify([null, String(++ref), "phoenix", "heartbeat", {}])), 30_000);
    };
    ws.onmessage = ({ data }) => {
      const [, r, t, name, payload] = JSON.parse(data);
      if (t !== topic) return;
      if (name === "phx_reply") r === joinRef && payload.status === "ok" && joined(payload.response);
      else event(name, payload);
    };
    ws.onclose = () => {
      clearInterval(beat);
      if (!closed) setTimeout(open, 3000);
    };
  };
  open();
  return {
    push: (name, payload) => ws.readyState === 1 && ws.send(JSON.stringify([joinRef, String(++ref), topic, name, payload])),
    close: () => { closed = true; ws.close(); },
  };
}

// WebRTC data channels to every other device in the space. The relay only
// introduces them (the same protocol as the platform's own pages use).
function openMesh() {
  const me = crypto.randomUUID();
  const links = new Map();
  let iceServers = [];

  const drop = (peer, link) => {
    if (links.get(peer) !== link) return;
    links.delete(peer);
    link.pc.close();
    paint();
  };

  // A data channel message has a size limit, so a long one goes in frames.
  const wire = (link, dc) => {
    link.dc = dc;
    let parts = [];
    dc.onopen = paint;
    dc.onmessage = ({ data }) => {
      parts.push(data.slice(1));
      if (data[0] === ".") {
        deliver(parts.join(""));
        parts = [];
      }
    };
    dc.onclose = () => drop(link.peer, link);
  };

  const connect = (peer) => {
    const pc = new RTCPeerConnection({ iceServers });
    const link = { peer, pc, dc: null };
    links.get(peer)?.pc.close();
    links.set(peer, link);
    pc.onicecandidate = ({ candidate }) => candidate && signal(peer, { type: "ice", candidate });
    pc.ondatachannel = ({ channel: dc }) => wire(link, dc);
    pc.onconnectionstatechange = () => ["failed", "closed"].includes(pc.connectionState) && drop(peer, link);
    return link;
  };

  const live = (peer) => ["connecting", "connected"].includes(links.get(peer)?.pc.connectionState);

  const room = channel(`peers:${session.space}`, {
    joined(reply) {
      iceServers = reply.ice_servers || [];
      // The relay's time, for a device whose own clock is wrong.
      deliver(JSON.stringify({ relay: true, now: reply.now }));
      signal(null, { type: "hello" });
    },
    async event(name, { from, to, data: message }) {
      if (name !== "signal" || from === me || (to && to !== me)) return;

      if (message.type === "hello") {
        if (live(from)) return;
        // Of two devices, the one with the smaller id makes the offer.
        if (me > from) return signal(from, { type: "hello" });
        const link = connect(from);
        wire(link, link.pc.createDataChannel("sync"));
        await link.pc.setLocalDescription(await link.pc.createOffer());
        signal(from, { type: "offer", sdp: link.pc.localDescription });
      } else if (message.type === "offer") {
        const link = connect(from);
        await link.pc.setRemoteDescription(message.sdp);
        await link.pc.setLocalDescription(await link.pc.createAnswer());
        signal(from, { type: "answer", sdp: link.pc.localDescription });
      } else if (message.type === "answer") {
        await links.get(from)?.pc.setRemoteDescription(message.sdp);
      } else if (message.type === "ice") {
        await links.get(from)?.pc.addIceCandidate(message.candidate).catch(() => {});
      }
    },
  });

  function signal(to, data) {
    room.push("signal", { from: me, to, data });
  }

  const open = () => [...links.values()].filter((link) => link.dc?.readyState === "open");

  return {
    count: () => open().length,
    post(json) {
      for (const { dc } of open()) {
        for (let at = 0; at < json.length; at += FRAME) {
          dc.send((at + FRAME >= json.length ? "." : "+") + json.slice(at, at + FRAME));
        }
      }
    },
    close() {
      room.close();
      for (const link of links.values()) link.pc.close();
    },
  };
}

// A small marker over the app: sign in to sync, or how many devices are connected.
const pill = document.createElement("button");
pill.id = "phoenix-browser-sync";
pill.style.cssText =
  "position:fixed;right:12px;bottom:12px;z-index:2147483647;font:12px system-ui,sans-serif;padding:6px 10px;" +
  "border-radius:999px;border:1px solid #0002;background:#fffd;color:#333;cursor:pointer;display:none";

function paint() {
  if (!config) return;
  const peers = mesh?.count() ?? 0;
  pill.dataset.state = !session ? "signed-out" : waiting ? "waiting" : "syncing";
  pill.dataset.peers = peers;
  pill.textContent = !session
    ? "Sign in to sync"
    : waiting
      ? "New changes: click to show"
      : `Syncing · ${peers} other ${peers === 1 ? "device" : "devices"}`;
  pill.style.display = "block";
}

pill.onclick = () => {
  if (!session) return window.PhoenixBrowserSync.connect();
  if (waiting) {
    waiting = false;
    document.getElementById("app").contentWindow.location.reload();
    paint();
  }
};

if (config) {
  document.body.append(pill);
  paint();
}

window.PhoenixBrowserSync = {
  // Messages from the other devices go to PhoenixBrowser.Sync.Carrier.
  listen(handler) {
    deliver = handler;
  },
  // {configured, signedIn, hosting, peers, now}. `now` is the platform's
  // clock, when it was just asked.
  async status() {
    const known = await refresh();
    paint();
    return {
      configured: Boolean(config),
      signedIn: Boolean(session),
      hosting: known?.hosting ?? null,
      peers: mesh?.count() ?? 0,
      now: known?.now ?? null,
    };
  },
  // One round with the platform's log ("log") or the app's server ("sync").
  // The answer's text, or "version" | "unauthorized" | "gone" (not hosted
  // that way any more).
  async post(path, body) {
    const res = await api(`/${path}`, { method: "POST", body });
    if (res.status === 409) return "version";
    if (res.status === 401 || res.status === 403) return "unauthorized";
    if (res.status === 404) return (infoAt = 0), "gone";
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return await res.text();
  },
  send: (json) => mesh?.post(json),
  connect: () => location.assign(`${config.url}/connect/${config.app}`),
  signOut,
  // Data arrived from elsewhere. shortcut: the app is unchanged, so its page
  // is reloaded to show it. Not while the person is typing in it, and not
  // while it is on its way to another page (a reload would cancel that).
  changed() {
    clearTimeout(showing);
    showing = setTimeout(show, 250);
  },
};
