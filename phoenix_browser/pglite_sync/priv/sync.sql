-- Sync for a Postgres database that is one replica among several: a browser's
-- PGlite, or a server's Postgres. Statements are separated by a line holding
-- only "-- ;;" so they can be sent one at a time (PgliteSync.install/1).
--
-- The app writes its tables with ordinary SQL. Triggers record what each
-- transaction changed as one entry in sync_log, stamped with a hybrid
-- logical clock. Entries from other replicas are taken in with sync_merge,
-- which keeps the tables equal to "every entry held, applied in clock
-- order": an entry that sorts before ones already applied has those undone,
-- newest first, and all are applied again in order.
--
-- Clocks compare as bytes everywhere, hence collate "C".

create table if not exists sync_meta (key text primary key, value jsonb)
-- ;;
create table if not exists sync_tables (name text primary key, pk text not null)
-- ;;
create table if not exists sync_log (
  hlc text collate "C" primary key,
  origin text not null,
  name text not null,
  args jsonb not null,
  -- What applying it here overwrote: [[table, id, row | null], ...].
  undo jsonb not null default '[]'::jsonb,
  -- Why it has no effect here, if it has none.
  errors jsonb
)
-- ;;
-- Row changes of the transaction in progress, until it commits.
create table if not exists sync_ops (n bigserial primary key, txid bigint not null, op jsonb not null, undo jsonb not null)
-- ;;
create or replace function sync_get(k text) returns jsonb language sql stable as $$
  select value from sync_meta where key = k
$$
-- ;;
create or replace function sync_set(k text, v jsonb) returns void language sql as $$
  insert into sync_meta (key, value) values (k, v) on conflict (key) do update set value = excluded.value
$$
-- ;;
-- This replica's time in milliseconds. `set sync.now` overrides it, for tests.
create or replace function sync_now() returns bigint language sql stable as $$
  select coalesce(nullif(current_setting('sync.now', true), '')::bigint, floor(extract(epoch from clock_timestamp()) * 1000)::bigint)
       + coalesce((sync_get('offset') #>> '{}')::bigint, 0)
$$
-- ;;
create or replace function sync_later(a text, b text) returns text language sql immutable as $$
  select case when a is null then b when b is null then a when a collate "C" >= b collate "C" then a else b end
$$
-- ;;
-- The next clock for replica `id`: later than `latest` and not behind `now`.
create or replace function sync_hlc_next(latest text, now bigint, id text) returns text language plpgsql immutable as $$
declare
  wall bigint := now;
  counter int := 0;
begin
  if latest is not null and substr(latest, 1, 15)::bigint >= now then
    wall := substr(latest, 1, 15)::bigint;
    counter := substr(latest, 17, 6)::int + 1;
  end if;
  return lpad(wall::text, 15, '0') || ':' || lpad(counter::text, 6, '0') || ':' || id;
end $$
-- ;;
-- Per device, the newer clock of two vectors.
create or replace function sync_vmax(a jsonb, b jsonb) returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb)
  from (select k, max(v collate "C") as v
        from (select key as k, value #>> '{}' as v from jsonb_each(coalesce(a, '{}'::jsonb))
              union all
              select key, value #>> '{}' from jsonb_each(coalesce(b, '{}'::jsonb))) pair
        group by k) newest
$$
-- ;;
-- Gives the replica its id, once. Returns the id.
create or replace function sync_init(want text default null) returns text language plpgsql as $$
begin
  if sync_get('id') is null then
    perform sync_set('id', to_jsonb(coalesce(want, substr(md5(random()::text || clock_timestamp()::text), 1, 8))));
    perform sync_set('vector', '{}'::jsonb);
  end if;
  return sync_get('id') #>> '{}';
end $$
-- ;;
create or replace function sync_capture() returns trigger language plpgsql as $$
declare
  pk text := tg_argv[0];
  changed jsonb;
begin
  -- Changes sync itself makes are not this replica's own.
  if current_setting('sync.applying', true) = 'on' then return null; end if;

  if tg_op = 'INSERT' then
    insert into sync_ops (txid, op, undo) values (txid_current(),
      jsonb_build_array('put', tg_table_name, to_jsonb(new) ->> pk, to_jsonb(new)),
      jsonb_build_array(tg_table_name, to_jsonb(new) ->> pk, null));
  elsif tg_op = 'UPDATE' then
    select jsonb_object_agg(n.key, n.value) into changed
    from jsonb_each(to_jsonb(new)) n
    where n.value is distinct from (to_jsonb(old) -> n.key);

    if changed is not null then
      insert into sync_ops (txid, op, undo) values (txid_current(),
        jsonb_build_array('set', tg_table_name, to_jsonb(old) ->> pk, changed),
        jsonb_build_array(tg_table_name, to_jsonb(old) ->> pk, to_jsonb(old)));
    end if;
  else
    insert into sync_ops (txid, op, undo) values (txid_current(),
      jsonb_build_array('del', tg_table_name, to_jsonb(old) ->> pk),
      jsonb_build_array(tg_table_name, to_jsonb(old) ->> pk, to_jsonb(old)));
  end if;

  return null;
end $$
-- ;;
-- At commit: what the transaction changed becomes one entry.
create or replace function sync_fold() returns trigger language plpgsql as $$
declare
  ops jsonb;
  undos jsonb;
  id text := sync_init();
  hlc text;
begin
  with gone as (delete from sync_ops where txid = new.txid returning n, op, undo)
  select jsonb_agg(op order by n), jsonb_agg(undo order by n) into ops, undos from gone;

  if ops is null then return null; end if;

  hlc := sync_hlc_next(sync_get('hlc') #>> '{}', sync_now(), id);
  insert into sync_log (hlc, origin, name, args, undo) values (hlc, id, 'rows', jsonb_build_object('ops', ops), undos);
  perform sync_set('hlc', to_jsonb(hlc));
  perform sync_set('head', to_jsonb(hlc));
  perform sync_set('vector', sync_vmax(sync_get('vector'), jsonb_build_object(id, hlc)));
  -- Whoever carries entries to other replicas listens for this.
  perform pg_notify('sync', hlc);
  return null;
end $$
-- ;;
drop trigger if exists sync_fold on sync_ops
-- ;;
create constraint trigger sync_fold after insert on sync_ops deferrable initially deferred for each row execute function sync_fold()
-- ;;
-- Starts syncing a table. It needs a primary key of one column.
create or replace function sync_track(tbl text) returns void language plpgsql as $$
declare
  pk text;
  n int;
begin
  select min(a.attname), count(*) into pk, n
  from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
  where i.indrelid = to_regclass(quote_ident(tbl)) and i.indisprimary;

  if n is distinct from 1 then
    raise exception 'sync_track: % needs a primary key of exactly one column', tbl;
  end if;

  insert into sync_tables (name, pk) values (tbl, pk) on conflict (name) do update set pk = excluded.pk;
  execute format('drop trigger if exists sync_capture on %I', tbl);
  execute format('create trigger sync_capture after insert or update or delete on %I for each row execute function sync_capture(%L)', tbl, pk);
end $$
-- ;;
-- Writes a whole row, new or not.
create or replace function sync_put(tbl text, pk text, r jsonb) returns void language plpgsql as $$
declare
  sets text;
begin
  select string_agg(format('%I = excluded.%I', attname, attname), ', ') into sets
  from pg_attribute
  where attrelid = to_regclass(quote_ident(tbl)) and attnum > 0 and not attisdropped and attname <> pk;

  execute format('insert into %I select * from jsonb_populate_record(null::%I, $1) on conflict (%I) do %s',
    tbl, tbl, pk, case when sets is null then 'nothing' else 'update set ' || sets end) using r;
end $$
-- ;;
-- Applies one row change as far as it makes sense here: a new row replaces
-- one with its id, columns set on a row that is gone are dropped. Returns
-- what it overwrote: [table, id, row | null].
create or replace function sync_apply_op(op jsonb) returns jsonb language plpgsql as $$
declare
  verb text := op ->> 0;
  tbl text := op ->> 1;
  id text := op ->> 2;
  body jsonb := op -> 3;
  v_pk text;
  was jsonb;
begin
  select t.pk into v_pk from sync_tables t where t.name = tbl;

  if v_pk is null or id is null or jsonb_typeof(op -> 2) <> 'string' then
    raise exception 'unknown or malformed change' using errcode = 'SY001';
  end if;

  execute format('select to_jsonb(t) from %I t where t.%I::text = $1', tbl, v_pk) into was using id;

  if verb = 'put' and jsonb_typeof(body) = 'object' and body ->> v_pk = id then
    perform sync_put(tbl, v_pk, body);
  elsif verb = 'set' and jsonb_typeof(body) = 'object' and coalesce(body ->> v_pk, id) = id then
    if was is not null then perform sync_put(tbl, v_pk, was || body); end if;
  elsif verb = 'del' and body is null then
    execute format('delete from %I t where t.%I::text = $1', tbl, v_pk) using id;
  else
    raise exception 'unknown or malformed change' using errcode = 'SY001';
  end if;

  return jsonb_build_array(tbl, id, was);
end $$
-- ;;
-- Puts back what an entry overwrote, last change first.
create or replace function sync_restore(undo jsonb) returns void language plpgsql as $$
declare
  u jsonb;
  v_pk text;
begin
  for u in select value from jsonb_array_elements(undo) with ordinality as e(value, n) order by n desc loop
    select t.pk into v_pk from sync_tables t where t.name = u ->> 0;

    if jsonb_typeof(u -> 2) = 'object' then
      perform sync_put(u ->> 0, v_pk, u -> 2);
    else
      execute format('delete from %I t where t.%I::text = $1', u ->> 0, v_pk) using u ->> 1;
    end if;
  end loop;
end $$
-- ;;
-- Applies an entry whole or not at all. One that breaks a constraint of the
-- tables (a unique index, say) has no effect, and `errors` says why.
create or replace function sync_apply(name text, args jsonb, out undo jsonb, out errors jsonb) language plpgsql as $$
declare
  op jsonb;
  t record;
  broken text;
begin
  undo := '[]'::jsonb;
  errors := null;

  begin
    if name not in ('rows', 'checkpoint') or jsonb_typeof(args -> 'ops') is distinct from 'array' then
      raise exception 'unknown or malformed change' using errcode = 'SY001';
    end if;

    -- A checkpoint is every row there is, onto tables emptied for it.
    if name = 'checkpoint' then
      for t in select s.name from sync_tables s loop execute format('delete from %I', t.name); end loop;
    end if;

    for op in select value from jsonb_array_elements(args -> 'ops') loop
      undo := undo || jsonb_build_array(sync_apply_op(op));
    end loop;

    -- Nothing is applied before a checkpoint, so it is never undone.
    if name = 'checkpoint' then undo := '[]'::jsonb; end if;
  exception
    when unique_violation then
      get stacked diagnostics broken = constraint_name;
      undo := '[]'::jsonb; errors := jsonb_build_object('unique', jsonb_build_array(broken));
    when foreign_key_violation then
      get stacked diagnostics broken = constraint_name;
      undo := '[]'::jsonb; errors := jsonb_build_object('foreign_key', jsonb_build_array(broken));
    when check_violation then
      get stacked diagnostics broken = constraint_name;
      undo := '[]'::jsonb; errors := jsonb_build_object('check', jsonb_build_array(broken));
    when others then
      if sqlstate = 'SY001' then
        undo := '[]'::jsonb; errors := jsonb_build_object('change', jsonb_build_array('unknown or malformed'));
      elsif sqlstate like '22%' or sqlstate like '23%' then
        undo := '[]'::jsonb; errors := jsonb_build_object('error', jsonb_build_array(sqlerrm));
      else
        raise;
      end if;
  end;
end $$
-- ;;
-- Takes in a checkpoint newer than the one the log starts at: the changes
-- it stands for are dropped, the tables become its rows, and what is held
-- from later goes on top. This replica's own changes from before it that it
-- does not stand for are made again, as new. Returns 1 if taken, else 0.
create or replace function sync_take_checkpoint(p_hlc text, p_origin text, p_args jsonb) returns int language plpgsql as $$
declare
  v_id text := sync_init();
  v_now bigint := sync_now();
  covers jsonb := p_args -> 'covers';
  later jsonb;
  mine jsonb;
  e record;
  a record;
  newest text;
  stamped boolean := false;
begin
  if jsonb_typeof(covers) is distinct from 'object' or covers = '{}'::jsonb
     or jsonb_typeof(p_args -> 'ops') is distinct from 'array'
     or exists (select 1 from jsonb_each(covers) c where jsonb_typeof(c.value) <> 'string' or (c.value #>> '{}') !~ '^\d{15}:\d{6}:[A-Za-z0-9_-]{1,64}$')
     or p_hlc is distinct from (select max((c.value #>> '{}') collate "C") from jsonb_each(covers) c) then
    return 0;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('hlc', l.hlc, 'origin', l.origin, 'name', l.name, 'args', l.args) order by l.hlc), '[]'::jsonb) into later
  from sync_log l
  where l.name <> 'checkpoint' and l.hlc > coalesce(covers ->> l.origin, '') and l.hlc > p_hlc;

  select coalesce(jsonb_agg(jsonb_build_object('hlc', l.hlc, 'origin', l.origin, 'name', l.name, 'args', l.args) order by l.hlc), '[]'::jsonb) into mine
  from sync_log l
  where l.name <> 'checkpoint' and l.hlc > coalesce(covers ->> l.origin, '') and l.hlc <= p_hlc and l.origin = v_id;

  delete from sync_log;
  select * into a from sync_apply('checkpoint', p_args);
  insert into sync_log (hlc, origin, name, args, undo, errors) values (p_hlc, p_origin, 'checkpoint', p_args, '[]'::jsonb, a.errors);
  newest := sync_later(p_hlc, sync_get('hlc') #>> '{}');

  for e in select * from jsonb_to_recordset(later) as x(hlc text, origin text, name text, args jsonb) order by hlc collate "C" loop
    select * into a from sync_apply(e.name, e.args);
    insert into sync_log (hlc, origin, name, args, undo, errors) values (e.hlc, e.origin, e.name, e.args, a.undo, a.errors);
    newest := sync_later(newest, e.hlc);
  end loop;

  for e in select * from jsonb_to_recordset(mine) as x(hlc text, origin text, name text, args jsonb) order by hlc collate "C" loop
    newest := sync_hlc_next(newest, v_now, v_id);
    select * into a from sync_apply(e.name, e.args);
    insert into sync_log (hlc, origin, name, args, undo, errors) values (newest, v_id, e.name, e.args, a.undo, a.errors);
    stamped := true;
  end loop;

  perform sync_set('checkpoint', to_jsonb(p_hlc));
  perform sync_set('hlc', to_jsonb(newest));
  perform sync_set('head', to_jsonb(newest));
  perform sync_set('vector', sync_vmax(sync_vmax(sync_get('vector'), covers),
    case when stamped then jsonb_build_object(v_id, newest) else '{}'::jsonb end));
  return 1;
end $$
-- ;;
-- Takes in entries from another replica: [{"hlc", "origin", "name", "args"}].
-- Returns {"added", "rewound", "ahead"}: how many were new here, how many
-- applied ones had to be undone to fit them in, and how many were left out
-- because their clock is more than five minutes ahead of this replica's.
create or replace function sync_merge(entries jsonb) returns jsonb language plpgsql as $$
declare
  v_now bigint := sync_now();
  v_cp text;
  v_vector jsonb;
  ahead int;
  restored int := 0;
  rewound int := 0;
  added int := 0;
  first text;
  newest text;
  r record;
  a record;
begin
  perform sync_init();

  if jsonb_typeof(entries) is distinct from 'array' or exists (
       select 1 from jsonb_to_recordset(entries) as e(hlc text, origin text, name text, args jsonb)
       where e.hlc is null or e.hlc !~ '^\d{15}:\d{6}:[A-Za-z0-9_-]{1,64}$' or e.origin is distinct from split_part(e.hlc, ':', 3)
          or e.name is null or length(e.name) > 64 or e.args is null) then
    raise exception 'malformed entries' using errcode = 'SY002';
  end if;

  perform set_config('sync.applying', 'on', true);

  select count(*) into ahead
  from jsonb_to_recordset(entries) as e(hlc text) where substr(e.hlc, 1, 15)::bigint > v_now + 300000;

  create temp table if not exists sync_incoming (hlc text collate "C" primary key, origin text, name text, args jsonb);
  truncate sync_incoming;

  insert into sync_incoming
  select distinct on (e.hlc) e.hlc, e.origin, e.name, e.args
  from jsonb_to_recordset(entries) as e(hlc text, origin text, name text, args jsonb)
  where substr(e.hlc, 1, 15)::bigint <= v_now + 300000;

  -- The newest checkpoint among them, if it is newer than ours.
  select i.* into r from sync_incoming i where i.name = 'checkpoint' order by i.hlc desc limit 1;

  if found and r.hlc > coalesce(sync_get('checkpoint') #>> '{}', '') then
    restored := sync_take_checkpoint(r.hlc, r.origin, r.args);
  end if;

  delete from sync_incoming where name = 'checkpoint';
  v_cp := coalesce(sync_get('checkpoint') #>> '{}', '');
  v_vector := coalesce(sync_get('vector'), '{}'::jsonb);

  -- At or before the checkpoint a change no longer counts. It is noted as
  -- seen, so nobody offers it again.
  select sync_vmax(v_vector, coalesce(jsonb_object_agg(v.origin, v.hlc), '{}'::jsonb)) into v_vector
  from (select i.origin, max(i.hlc) as hlc from sync_incoming i where i.hlc <= v_cp group by i.origin) v;

  delete from sync_incoming where hlc <= v_cp;
  -- Replicas pass on a device's entries oldest first, so anything at or
  -- before the newest held from it is held.
  delete from sync_incoming i where i.hlc <= coalesce(sync_get('vector') ->> i.origin, '');

  select min(i.hlc), max(i.hlc), count(*) into first, newest, added from sync_incoming i;

  if added > 0 then
    for r in select l.hlc, l.undo from sync_log l where l.hlc > first order by l.hlc desc loop
      perform sync_restore(r.undo);
      rewound := rewound + 1;
    end loop;

    insert into sync_log (hlc, origin, name, args) select i.hlc, i.origin, i.name, i.args from sync_incoming i;

    for r in select l.hlc, l.name, l.args from sync_log l where l.hlc >= first order by l.hlc loop
      select * into a from sync_apply(r.name, r.args);
      update sync_log set undo = a.undo, errors = a.errors where hlc = r.hlc;
    end loop;

    select sync_vmax(v_vector, jsonb_object_agg(v.origin, v.hlc)) into v_vector
    from (select i.origin, max(i.hlc) as hlc from sync_incoming i group by i.origin) v;

    perform sync_set('hlc', to_jsonb(sync_later(sync_get('hlc') #>> '{}', newest)));
    perform sync_set('head', to_jsonb(sync_later(sync_get('head') #>> '{}', newest)));
  end if;

  perform sync_set('vector', v_vector);
  truncate sync_incoming;
  perform set_config('sync.applying', 'off', true);
  -- For whoever shows the data: it changed, and not by the app here.
  if added + restored > 0 then perform pg_notify('sync', 'merged'); end if;
  return jsonb_build_object('added', added + restored, 'rewound', rewound, 'ahead', ahead);
end $$
-- ;;
-- Entries a replica holding `vector` lacks, oldest first, at most `lim`.
create or replace function sync_entries_for(vector jsonb, lim int default 500) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object('hlc', s.hlc, 'origin', s.origin, 'name', s.name, 'args', s.args) order by s.hlc), '[]'::jsonb)
  from (select l.hlc, l.origin, l.name, l.args from sync_log l
        where l.hlc > coalesce(vector ->> l.origin, '') order by l.hlc limit lim) s
$$
-- ;;
-- A checkpoint of everything held: {"entry", "covers"}, or null when there
-- is nothing to cut short. Nothing changes here until it is merged.
create or replace function sync_checkpoint() returns jsonb language plpgsql stable as $$
declare
  head text := sync_get('head') #>> '{}';
  vector jsonb := coalesce(sync_get('vector'), '{}'::jsonb);
  ops jsonb := '[]'::jsonb;
  part jsonb;
  t record;
begin
  if (select count(*) from sync_log) <= 1 or head is null
     or head is distinct from (select max((v.value #>> '{}') collate "C") from jsonb_each(vector) v)
     or head is not distinct from (sync_get('checkpoint') #>> '{}') then
    return null;
  end if;

  for t in select s.name, s.pk from sync_tables s order by s.name collate "C" loop
    execute format('select coalesce(jsonb_agg(jsonb_build_array(''put'', %L, x.%I::text, to_jsonb(x)) order by x.%I::text collate "C"), ''[]''::jsonb) from %I x',
      t.name, t.pk, t.pk, t.name) into part;
    ops := ops || part;
  end loop;

  return jsonb_build_object(
    'entry', jsonb_build_object('hlc', head, 'origin', split_part(head, ':', 3), 'name', 'checkpoint',
                                'args', jsonb_build_object('ops', ops, 'covers', vector)),
    'covers', vector);
end $$
-- ;;
-- {"id", "pending", "head", "hlc", "checkpoint", "vector"}
create or replace function sync_status() returns jsonb language sql stable as $$
  select jsonb_build_object('id', sync_get('id'), 'pending', (select count(*) from sync_log), 'head', sync_get('head'), 'seq', sync_get('seq'), 'more', coalesce(sync_get('more'), 'false'::jsonb),
    'hlc', sync_get('hlc'), 'checkpoint', sync_get('checkpoint'), 'vector', coalesce(sync_get('vector'), '{}'::jsonb))
$$
-- ;;
-- With a server that holds the tables and decides (the app's own server):
-- changes go up, rows come down. Here the log holds only what the server
-- has not confirmed, applied on top of the rows it last sent.
--
-- Rows the server sent while a first, paged, pull is under way.
create table if not exists sync_seen (tbl text, id text, primary key (tbl, id))
-- ;;
-- The last changes the server refused, and why.
create table if not exists sync_verdicts (hlc text collate "C" primary key, entry jsonb not null, errors jsonb)
-- ;;
-- What to send the server next: the version held and the unconfirmed
-- changes. A long log goes first, in batches that ask for no rows back.
create or replace function sync_request(lim int default 500) returns jsonb language plpgsql stable as $$
declare
  v_seq bigint := (sync_get('seq') #>> '{}')::bigint;
  confirmed jsonb := coalesce(sync_get('confirmed'), '{}'::jsonb);
  -- "replace": we keep no rows of the server's, so it needn't say what was
  -- deleted, only what exists.
  base jsonb := jsonb_build_object('replace', v_seq is null);
  since bigint := coalesce((sync_get('page') #>> '{}')::bigint, v_seq, 0);
  unsent jsonb;
  n int;
begin
  if sync_get('more') = 'true'::jsonb then
    return base || jsonb_build_object('since', since, 'entries', '[]'::jsonb);
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('hlc', s.hlc, 'origin', s.origin, 'name', s.name, 'args', s.args) order by s.hlc) filter (where s.n <= lim), '[]'::jsonb), count(*)
  into unsent, n
  from (select l.*, row_number() over (order by l.hlc) as n from sync_log l
        where l.hlc > coalesce(confirmed ->> l.origin, '') order by l.hlc limit lim + 1) s;

  if n > lim then
    return base || jsonb_build_object('entries', unsent, 'pull', false);
  end if;

  return base || jsonb_build_object('since', since, 'entries', unsent);
end $$
-- ;;
-- Takes in the server's answer. Returns {"rows", "deleted", "confirmed",
-- "rejected"}: rows that arrived, rows deleted, changes of ours it has
-- taken, and changes it refused (kept in sync_verdicts, undone here).
-- Writes a whole row the server has, removing rows here that hold a unique
-- value it needs: they are stale (the server can't have both).
create or replace function sync_put_over(tbl text, pk text, r jsonb) returns void language plpgsql as $$
declare
  cname text;
  cond text;
begin
  for attempt in 1..8 loop
    begin
      perform sync_put(tbl, pk, r);
      return;
    exception when unique_violation then
      get stacked diagnostics cname = constraint_name;

      -- The index's columns. One over an expression has none to compare by.
      select string_agg(format('x.%I is not distinct from n.%I', a.attname, a.attname), ' and ') into cond
      from pg_index i
      join pg_class c on c.oid = i.indexrelid and c.relname = cname
      join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
      where i.indrelid = to_regclass(quote_ident(tbl)) and i.indexprs is null;

      if cond is null then
        raise exception 'sync: a row of % collides on %, which is not over plain columns', tbl, cname;
      end if;

      execute format('delete from %I x using jsonb_populate_record(null::%I, $1) n where x.%I is distinct from n.%I and %s',
        tbl, tbl, pk, pk, cond) using r;
    end;
  end loop;

  raise exception 'sync: could not make room for a row of %', tbl;
end $$
-- ;;
create or replace function sync_absorb(reply jsonb) returns jsonb language plpgsql as $$
declare
  todo jsonb;
  later jsonb;
  moved boolean;
  v_seq bigint := (sync_get('seq') #>> '{}')::bigint;
  confirmed jsonb;
  replacing boolean;
  complete boolean;
  n_rows int := 0;
  n_deleted int := 0;
  n_confirmed int := 0;
  n_rejected int := 0;
  r record;
  t record;
  a record;
  v_row jsonb;
begin
  perform sync_init();

  if jsonb_typeof(reply) is distinct from 'object'
     or (reply ? 'confirmed' and jsonb_typeof(reply -> 'confirmed') <> 'object')
     or not (reply ? 'confirmed' or reply ? 'seq') then
    raise exception 'malformed reply' using errcode = 'SY002';
  end if;

  perform set_config('sync.applying', 'on', true);
  confirmed := sync_vmax(sync_get('confirmed'), reply -> 'confirmed');

  insert into sync_verdicts (hlc, entry, errors)
  select l.hlc, jsonb_build_object('hlc', l.hlc, 'origin', l.origin, 'name', l.name, 'args', l.args), v.value -> 'errors'
  from jsonb_array_elements(case when jsonb_typeof(reply -> 'results') = 'array' then reply -> 'results' else '[]'::jsonb end) v
  join sync_log l on l.hlc = v.value ->> 'hlc'
  where v.value ->> 'status' = 'rejected'
  on conflict (hlc) do nothing;

  get diagnostics n_rejected = row_count;
  delete from sync_verdicts where hlc not in (select v.hlc from sync_verdicts v order by v.hlc desc limit 10);

  if reply ? 'seq' then
    if jsonb_typeof(reply -> 'seq') <> 'number' or jsonb_typeof(reply -> 'rows') is distinct from 'object'
       or jsonb_typeof(reply -> 'deletes') is distinct from 'object' then
      raise exception 'malformed reply' using errcode = 'SY002';
    end if;

    -- The server no longer knows what changed since our version: start over.
    if reply -> 'reset' = 'true'::jsonb and v_seq is not null then
      v_seq := null;
      delete from sync_meta where key in ('seq', 'page');
      delete from sync_seen;
    end if;

    replacing := v_seq is null;
    complete := reply -> 'more' is distinct from 'true'::jsonb;

    -- Back to the rows the server last sent...
    for r in select l.undo from sync_log l order by l.hlc desc loop
      perform sync_restore(r.undo);
    end loop;

    -- ...forward to the ones it sends now. Deletes first: a row deleted and
    -- created again since we last asked exists.
    for t in select s.name, s.pk, d.value as ids from jsonb_each(reply -> 'deletes') d join sync_tables s on s.name = d.key loop
      execute format('delete from %I x where x.%I::text in (select jsonb_array_elements_text($1))', t.name, t.pk) using t.ids;
      -- Counted as the server listed them, whether or not they were here.
      n_deleted := n_deleted + jsonb_array_length(t.ids);
      delete from sync_seen s where s.tbl = t.name and s.id in (select jsonb_array_elements_text(t.ids));
    end loop;

    -- The server's rows agree with each other, but not one at a time with
    -- what is here: a row may take a unique value another row here still
    -- has, until that one's own change is applied. So a row that collides
    -- waits for the rest and is tried again; and when nothing moves any
    -- more (two rows swapped values, or the other row's change is in a
    -- later answer), the row in its way here is removed: the server no
    -- longer has it like that.
    for t in select s.name, s.pk, d.value as incoming from jsonb_each(reply -> 'rows') d join sync_tables s on s.name = d.key loop
      todo := t.incoming;

      loop
        later := '[]'::jsonb;
        moved := false;

        for v_row in select value from jsonb_array_elements(todo) loop
          begin
            perform sync_put(t.name, t.pk, v_row);
            moved := true;
          exception when unique_violation then
            later := later || jsonb_build_array(v_row);
          end;
        end loop;

        exit when later = '[]'::jsonb;

        if not moved then
          for v_row in select value from jsonb_array_elements(later) loop
            perform sync_put_over(t.name, t.pk, v_row);
          end loop;

          exit;
        end if;

        todo := later;
      end loop;

      n_rows := n_rows + jsonb_array_length(t.incoming);

      if replacing then
        insert into sync_seen (tbl, id)
        select t.name, e.value ->> t.pk from jsonb_array_elements(t.incoming) e on conflict do nothing;
      end if;
    end loop;

    -- A pull from nothing has now seen every row the server has.
    if replacing and complete then
      for t in select s.name, s.pk from sync_tables s loop
        execute format('delete from %I x where not exists (select 1 from sync_seen s where s.tbl = %L and s.id = x.%I::text)', t.name, t.name, t.pk);
      end loop;

      delete from sync_seen;
    end if;

    if complete then
      delete from sync_log l where l.hlc <= coalesce(confirmed ->> l.origin, '');
      get diagnostics n_confirmed = row_count;
    end if;

    -- ...and what is still ours on top.
    for r in select l.hlc, l.name, l.args from sync_log l order by l.hlc loop
      select * into a from sync_apply(r.name, r.args);
      update sync_log set undo = a.undo, errors = a.errors where hlc = r.hlc;
    end loop;

    if complete or not replacing then
      perform sync_set('seq', reply -> 'seq');
    end if;

    if replacing and not complete then
      perform sync_set('page', reply -> 'seq');
    else
      delete from sync_meta where key = 'page';
    end if;

    perform sync_set('more', to_jsonb(not complete));
  elsif v_seq is null then
    -- The answer to a batch that asked for no rows, before the first pull:
    -- nothing here is the server's yet, so what it has taken just leaves
    -- the log. The pull then replaces every row.
    delete from sync_log l where l.hlc <= coalesce(confirmed ->> l.origin, '');
    get diagnostics n_confirmed = row_count;
  end if;

  perform sync_set('confirmed', confirmed);
  perform sync_set('vector', sync_vmax(sync_get('vector'), confirmed));
  perform sync_set('hlc', to_jsonb(sync_later(sync_get('hlc') #>> '{}', (select max((c.value #>> '{}') collate "C") from jsonb_each(confirmed) c))));
  perform set_config('sync.applying', 'off', true);
  if n_rows + n_deleted + n_confirmed + n_rejected > 0 then perform pg_notify('sync', 'merged'); end if;
  return jsonb_build_object('rows', n_rows, 'deleted', n_deleted, 'confirmed', n_confirmed, 'rejected', n_rejected);
end $$
-- ;;
-- Changes waiting on the server and ones it refused, newest first:
-- [{"hlc", "origin", "name", "args", "state", "errors"}], state "unconfirmed",
-- "failing" (no effect here either) or "rejected".
create or replace function sync_activity(lim int default 20) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(x.e order by x.hlc desc), '[]'::jsonb)
  from (select y.hlc, y.e from (
          select l.hlc, jsonb_build_object('hlc', l.hlc, 'origin', l.origin, 'name', l.name, 'args', l.args,
                   'state', case when l.errors is null then 'unconfirmed' else 'failing' end, 'errors', l.errors) as e
          from sync_log l where l.name <> 'checkpoint'
          union all
          select v.hlc, v.entry || jsonb_build_object('state', 'rejected', 'errors', v.errors) from sync_verdicts v
            where not exists (select 1 from sync_log l where l.hlc = v.hlc)) y
        order by y.hlc desc limit lim) x
$$
-- ;;
-- A server said what time it is. A device whose clock is far off stamps by
-- the server's from here on, and what it stamped in the future is stamped
-- again as new: nobody would take those changes as they are. Returns how
-- many were stamped again.
create or replace function sync_clock(server_now bigint) returns int language plpgsql as $$
declare
  v_id text := sync_init();
  was bigint := coalesce((sync_get('offset') #>> '{}')::bigint, 0);
  drift bigint := server_now - (sync_now() - was);
  lim bigint := server_now + 300000;
  first text;
  newest text;
  future jsonb;
  r record;
  a record;
  n int := 0;
begin
  perform sync_set('offset', to_jsonb(case when abs(drift) > 300000 then drift else 0 end));

  select min(l.hlc), jsonb_agg(jsonb_build_object('name', l.name, 'args', l.args) order by l.hlc) into first, future
  from sync_log l where l.origin = v_id and l.name <> 'checkpoint' and substr(l.hlc, 1, 15)::bigint > lim;

  if first is null then
    -- Nothing to stamp again, but the clock itself may have run ahead.
    if substr(coalesce(sync_get('hlc') #>> '{}', ''), 1, 15) > lpad(lim::text, 15, '0') then
      perform sync_set('hlc', coalesce(sync_get('head'), 'null'::jsonb));
    end if;

    return 0;
  end if;

  perform set_config('sync.applying', 'on', true);

  for r in select l.undo from sync_log l where l.hlc >= first order by l.hlc desc loop
    perform sync_restore(r.undo);
  end loop;

  delete from sync_log l where l.origin = v_id and l.name <> 'checkpoint' and substr(l.hlc, 1, 15)::bigint > lim;

  for r in select l.hlc, l.name, l.args from sync_log l where l.hlc >= first order by l.hlc loop
    select * into a from sync_apply(r.name, r.args);
    update sync_log set undo = a.undo, errors = a.errors where hlc = r.hlc;
  end loop;

  select max(x.hlc collate "C") into newest
  from (select l.hlc from sync_log l
        union all
        select v.value #>> '{}' from jsonb_each(coalesce(sync_get('vector'), '{}'::jsonb)) v where v.key <> v_id) x;

  for r in select f.value ->> 'name' as name, f.value -> 'args' as args from jsonb_array_elements(future) with ordinality as f(value, n) order by f.n loop
    newest := sync_hlc_next(newest, server_now, v_id);
    select * into a from sync_apply(r.name, r.args);
    insert into sync_log (hlc, origin, name, args, undo, errors) values (newest, v_id, r.name, r.args, a.undo, a.errors);
    n := n + 1;
  end loop;

  perform sync_set('hlc', to_jsonb(newest));
  perform sync_set('head', to_jsonb(newest));
  perform sync_set('vector', (coalesce(sync_get('vector'), '{}'::jsonb) - v_id) || jsonb_build_object(v_id, newest));
  perform set_config('sync.applying', 'off', true);
  perform pg_notify('sync', 'merged');
  return n;
end $$
