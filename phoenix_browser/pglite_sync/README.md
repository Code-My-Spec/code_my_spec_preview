# pglite_sync

Sync for an app whose database is Postgres on every device: PGlite in a
browser, Postgres on a server. The app keeps writing its tables with ordinary
SQL (Ecto with the Postgres adapter). Everything here lives in the database,
as the functions and triggers of `priv/sync.sql`:

- what a transaction changed becomes one entry in `sync_log`, stamped with a
  hybrid logical clock;
- `sync_merge` takes in entries from other replicas and keeps the tables
  equal to "every entry held, applied in clock order";
- `sync_checkpoint` cuts a history down to one entry holding every row.

`PgliteSync` is a thin Elixir wrapper that takes a query function, so the
same calls drive Postgrex on a server and the bridge to PGlite in a browser.

## Status

Proven: the test suite against Postgres 15 and 19 (`mix test`, needs a local
Postgres: `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`, default
postgres/postgres on localhost), and the same SQL inside PGlite in three
headless browsers exchanging entries.

Not built yet: the browser process that talks to the relay and the hosted log
(`Local.Sync.Replica` in browser_lv does that for the store this replaces),
the tier where an app's own server holds the tables, re-stamping after a
device's clock was far ahead, tables with composite primary keys, and schema
changes between app versions.
