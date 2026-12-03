// Loaded first in each of the app's pages (the Service Worker adds it, see
// __sw.js). A Service Worker can't answer WebSockets, so this page's
// same-origin ones go to the BEAM through the host page instead
// (phoenixBrowserSocket in __host.js, PhoenixBrowser.WebSocket in Elixir).
// Without a host page there's no WebSocket at all, and Phoenix long-polls.
(() => {
  const bridge = window.parent !== window ? window.parent.phoenixBrowserSocket : undefined;
  if (!bridge) {
    window.WebSocket = undefined;
    return;
  }

  const Native = window.WebSocket;
  const live = new Set();

  class BrowserSocket extends EventTarget {
    static CONNECTING = 0;
    static OPEN = 1;
    static CLOSING = 2;
    static CLOSED = 3;

    constructor(url, protocols = []) {
      const target = new URL(url, location.href);
      if (target.host !== location.host) return new Native(url, protocols);
      super();
      this.url = target.href;
      this.protocol = "";
      this.extensions = "";
      this.binaryType = "blob";
      this.bufferedAmount = 0;
      this.readyState = BrowserSocket.CONNECTING;
      this.onopen = this.onmessage = this.onclose = this.onerror = null;

      // The handshake is an http(s) request to the endpoint.
      target.protocol = target.protocol === "wss:" ? "https:" : "http:";
      this.id = bridge.open(target.href, [].concat(protocols), {
        open: () => {
          this.readyState = BrowserSocket.OPEN;
          live.add(this);
          this.emit(new Event("open"));
        },
        frame: (op, data) => {
          if (this.readyState !== BrowserSocket.OPEN) return;
          this.emit(new MessageEvent("message", { data: op === "binary" ? this.binary(data) : data }));
        },
        close: (code) => {
          if (code !== 1000) this.emit(new Event("error"));
          this.closed(code);
        },
      });
    }

    send(data) {
      if (this.readyState === BrowserSocket.CONNECTING) {
        throw new DOMException("Still in CONNECTING state.", "InvalidStateError");
      }
      if (this.readyState !== BrowserSocket.OPEN) return;
      if (typeof data === "string") return bridge.send(this.id, "text", data);
      const view = ArrayBuffer.isView(data)
        ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength)
        : new Uint8Array(data);
      bridge.send(this.id, "binary", view.slice());
    }

    close(code = 1000) {
      if (this.readyState >= BrowserSocket.CLOSING) return;
      this.readyState = BrowserSocket.CLOSING;
      bridge.close(this.id);
      setTimeout(() => this.closed(code));
    }

    closed(code) {
      if (this.readyState === BrowserSocket.CLOSED) return;
      this.readyState = BrowserSocket.CLOSED;
      live.delete(this);
      this.emit(new CloseEvent("close", { code, wasClean: code === 1000 }));
    }

    // Bytes from the host page, as this page's own ArrayBuffer or Blob
    // (Phoenix checks `constructor === ArrayBuffer`, which fails across frames).
    binary(bytes) {
      const copy = new Uint8Array(bytes.length);
      copy.set(bytes);
      return this.binaryType === "arraybuffer" ? copy.buffer : new Blob([copy]);
    }

    emit(event) {
      this["on" + event.type]?.(event);
      this.dispatchEvent(event);
    }
  }

  window.WebSocket = BrowserSocket;
  window.addEventListener("pagehide", () => {
    for (const socket of live) bridge.close(socket.id);
  });
})();
