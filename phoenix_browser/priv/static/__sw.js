// Answers the app's requests from the BEAM running in the page that owns this
// tab. The page itself (top-level navigations) and everything under /__ come
// from the static host as usual.

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) => event.waitUntil(self.clients.claim()));

self.addEventListener("fetch", (event) => {
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;
  if (url.pathname.startsWith("/__")) return;
  if (event.request.mode === "navigate" && event.request.destination === "document") return;
  event.respondWith(forward(event.request));
});

// The page running the BEAM. A tab of its own is the usual case. Shown inside
// another site's page it is a nested frame, like the app frame it holds, so
// ask: only the host answers.
async function hostWindow() {
  const windows = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
  const hosts = windows.filter((c) => c.frameType === "top-level");
  if (hosts.length) return hosts.find((c) => c.focused) ?? hosts[0];
  return Promise.any(windows.map(isHost)).catch(() => undefined);
}

function isHost(client) {
  return new Promise((resolve, reject) => {
    const channel = new MessageChannel();
    channel.port1.onmessage = () => resolve(client);
    setTimeout(reject, 2000);
    client.postMessage({ type: "phoenix_browser:host?" }, [channel.port2]);
  });
}

async function forward(request) {
  const host = await hostWindow();
  if (!host) return new Response("The app isn't running in any tab.", { status: 503 });

  const body = ["GET", "HEAD"].includes(request.method) ? undefined : new Uint8Array(await request.arrayBuffer());
  const message = {
    type: "phoenix_browser:request",
    request: {
      method: request.method,
      url: request.url,
      headers: [...request.headers],
      ...(body ? { body } : {}),
    },
  };

  const channel = new MessageChannel();
  const answer = new Promise((resolve) => (channel.port1.onmessage = (e) => resolve(e.data)));
  host.postMessage(message, [channel.port2]);
  const { ok, reply, error } = await answer;
  if (!ok) return new Response(error, { status: 502, headers: { "content-type": "text/plain" } });

  const headers = new Headers();
  for (const [name, value] of reply.headers) {
    // Cookies are kept by the BEAM; browsers drop set-cookie from SW responses anyway.
    if (name.toLowerCase() !== "set-cookie") headers.append(name, value);
  }
  headers.set("cross-origin-embedder-policy", "require-corp");
  headers.set("cross-origin-resource-policy", "same-origin");
  headers.delete("content-encoding");
  headers.delete("content-length");

  let responseBody = [101, 204, 205, 304].includes(reply.status) ? null : reply.body;
  if (responseBody != null && (headers.get("content-type") ?? "").startsWith("text/html")) {
    responseBody = withoutWebSocket(responseBody);
  }
  return new Response(responseBody, { status: reply.status, headers });
}

// There's no server to hold a WebSocket open, so make Phoenix's socket use
// long polling, which works over plain requests.
function withoutWebSocket(body) {
  const html = typeof body === "string" ? body : new TextDecoder().decode(body);
  const shim = "<script>window.WebSocket = undefined;</script>";
  return /<head[^>]*>/i.test(html) ? html.replace(/<head[^>]*>/i, (m) => m + shim) : shim + html;
}
