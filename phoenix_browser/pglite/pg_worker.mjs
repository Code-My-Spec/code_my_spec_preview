// PGlite's IndexedDB filesystem leaves one ENOENT (errno 44) rejection
// unhandled when it boots a brand-new database; the database is fine.
self.addEventListener("unhandledrejection", (e) => {
  if (e.reason?.name === "ErrnoError" && e.reason?.errno === 44) e.preventDefault();
});

// The app's Postgres: PGlite in a Web Worker, persisted to IndexedDB. It
// speaks the Postgres wire protocol, so the app's Postgrex connection sends it
// raw protocol bytes ({id, bytes}) and gets PGlite's reply bytes back.
import { PGlite } from "./index.js";
// citext: the stock phx.gen.auth migration runs CREATE EXTENSION citext.
import { citext } from "./contrib/citext.js";

const ready = PGlite.create(`idb://${self.name || "phoenix-browser"}`, { relaxedDurability: true, extensions: { citext } });

// One message at a time, in order: it's a single Postgres session.
let queue = Promise.resolve();

self.onmessage = ({ data: { id, bytes } }) => {
  queue = queue.then(async () => {
    try {
      const db = await ready;
      const reply = await db.execProtocolRaw(bytes);
      self.postMessage({ id, ok: true, bytes: reply }, [reply.buffer]);
    } catch (e) {
      self.postMessage({ id, ok: false, error: String(e?.message ?? e) });
    }
  });
};
