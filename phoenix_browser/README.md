# phoenix_browser

Runs a regular Phoenix app in the browser, with no server: the BEAM on
Popcorn (WebAssembly), the app's requests answered through a Service Worker,
and its Ecto repos on PGlite saved to IndexedDB. The app itself doesn't
change; the preview builder adds this as a path dep and runs:

    MIX_ENV=prod mix phoenix_browser.build --out-dir dist

See `PhoenixBrowser` and `Mix.Tasks.PhoenixBrowser.Build`. `pglite/` is
PGlite's browser build (Apache 2.0, see `pglite/LICENSE`) plus `pg_worker.mjs`.
`priv/serve.mjs` serves a build locally with the headers it needs.
