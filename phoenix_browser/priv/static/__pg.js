// The page's handle on the app's database worker (/__pglite/pg_worker.mjs).
// PhoenixBrowser.PgSocket calls window.PhoenixBrowserPG.raw(base64) from the
// BEAM and gets PGlite's reply as base64.
const worker = new Worker("/__pglite/pg_worker.mjs", { type: "module" });
let seq = 0;
const pending = new Map();

worker.onmessage = ({ data: { id, ok, bytes, error } }) => {
  const p = pending.get(id);
  pending.delete(id);
  ok ? p.resolve(bytes) : p.reject(new Error(error));
};

const fromBase64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

function toBase64(bytes) {
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

window.PhoenixBrowserPG = {
  async raw(data) {
    const id = ++seq;
    const bytes = fromBase64(data);
    const reply = await new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      worker.postMessage({ id, bytes }, [bytes.buffer]);
    });
    return toBase64(reply);
  },
};
