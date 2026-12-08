defmodule PgliteSync do
  @moduledoc """
  Sync for an app whose database is Postgres on every device: PGlite in a
  browser, Postgres on a server. The app keeps writing its tables with
  ordinary SQL (Ecto, with the Postgres adapter); everything here lives in
  the database, as the functions and triggers of `priv/sync.sql`.

  What a transaction changed becomes one entry in a log. Replicas exchange
  entries (directly, or through a server that keeps them) and each applies
  them in the same order, so they end up with the same rows.

  Every function takes `query`, a `(sql, params) -> {:ok, %{rows: rows}} |
  {:error, term}` for the database in question, so the same code drives
  Postgrex on a server and the bridge to PGlite in a browser. JSON goes in
  and comes out as text.

      query = fn sql, params -> Postgrex.query(conn, sql, params) end
      PgliteSync.install(query)
      PgliteSync.track(query, "todos")
      # ... the app inserts, updates, deletes ...
      theirs = PgliteSync.entries_for(query, other_replicas_vector)
      PgliteSync.merge(query, entries_from_another_replica)
  """

  @external_resource Path.join(:code.priv_dir(:pglite_sync), "sync.sql")
  @statements @external_resource
              |> File.read!()
              |> String.split(~r/^-- ;;\s*$/m, trim: true)
              |> Enum.map(&String.trim/1)

  @doc "The statements that set a database up for sync, in order. Safe to run again."
  def statements, do: @statements

  # Changes whenever priv/sync.sql does.
  @fingerprint :crypto.hash(:sha256, Enum.join(@statements, "\n"))
               |> Base.encode16(case: :lower)
               |> binary_part(0, 16)

  @doc """
  Sets the database up, and gives the replica an id if it has none (`id` or
  a random one). A database already set up by this version is left alone, so
  this is cheap to call on every start.
  """
  def install(query, id \\ nil) do
    case query.("select sync_get('installed') #>> '{}'", []) do
      {:ok, %{rows: [[@fingerprint]]}} ->
        :ok

      _older_or_never ->
        Enum.each(@statements, &run!(query, &1, []))
        run!(query, "select sync_set('installed', to_jsonb($1::text))", [@fingerprint])
    end

    one!(query, "select sync_init($1)", [id])
  end

  @doc "Starts syncing a table. It needs a primary key of one column."
  def track(query, table) when is_binary(table),
    do: run!(query, "select sync_track($1)", [table]) && :ok

  @doc """
  Takes in entries from another replica: maps with `"hlc"`, `"origin"`,
  `"name"` and `"args"`. `{:ok, %{added: _, rewound: _, ahead: _}} | :error`
  for entries that are malformed.
  """
  def merge(query, entries) when is_list(entries) do
    case query.("select sync_merge($1::text::jsonb)::text", [encode(entries)]) do
      {:ok, %{rows: [[json]]}} ->
        %{"added" => added, "rewound" => rewound, "ahead" => ahead} = decode(json)
        {:ok, %{added: added, rewound: rewound, ahead: ahead}}

      {:error, _malformed} ->
        :error
    end
  end

  @doc "Entries a replica holding `vector` lacks, oldest first, at most `limit`."
  def entries_for(query, vector, limit \\ 500) when is_map(vector),
    do:
      json!(query, "select sync_entries_for($1::text::jsonb, $2::int)::text", [
        encode(vector),
        limit
      ])

  @doc "Per device, the newest entry held from it."
  def vector(query), do: status(query)["vector"]

  @doc "`{entry, covers}` for a checkpoint of everything held, or nil when there is nothing to cut short."
  def checkpoint(query) do
    case json!(query, "select sync_checkpoint()::text", []) do
      nil -> nil
      %{"entry" => entry, "covers" => covers} -> {entry, covers}
    end
  end

  @doc """
  What to send next to a server that holds the tables and decides: the
  version held and the unconfirmed changes, at most `limit`.
  """
  def request(query, limit \\ 500),
    do: json!(query, "select sync_request($1::int)::text", [limit])

  @doc """
  Takes in that server's answer: its rows replace ours, with what it has not
  confirmed applied on top. `{:ok, %{rows: _, deleted: _, confirmed: _,
  rejected: _}} | :error`.
  """
  def absorb(query, reply) when is_map(reply) do
    case query.("select sync_absorb($1::text::jsonb)::text", [encode(reply)]) do
      {:ok, %{rows: [[json]]}} ->
        %{"rows" => rows, "deleted" => deleted, "confirmed" => confirmed, "rejected" => rejected} =
          decode(json)

        {:ok, %{rows: rows, deleted: deleted, confirmed: confirmed, rejected: rejected}}

      {:error, _malformed} ->
        :error
    end
  end

  def absorb(_query, _malformed), do: :error

  @doc """
  A server said what time it is, in milliseconds. A device whose clock is
  far off is corrected from here on, and what it stamped in the future is
  stamped again. Returns how many changes that was.
  """
  def clock(query, server_now) when is_integer(server_now),
    do: one!(query, "select sync_clock($1::bigint)", [server_now])

  @doc "Changes waiting on the server and ones it refused, newest first, each with a `\"state\"`."
  def activity(query, limit \\ 20),
    do: json!(query, "select sync_activity($1::int)::text", [limit])

  @doc ~s(`%{"id", "pending", "head", "hlc", "seq", "more", "checkpoint", "vector"}`)
  def status(query), do: json!(query, "select sync_status()::text", [])

  @doc "Every entry held, oldest first."
  def log(query), do: entries_for(query, %{}, 1_000_000)

  defp json!(query, sql, params) do
    case one!(query, sql, params) do
      nil -> nil
      json -> decode(json)
    end
  end

  defp one!(query, sql, params) do
    %{rows: [[value]]} = run!(query, sql, params)
    value
  end

  defp run!(query, sql, params) do
    case query.(sql, params) do
      {:ok, result} -> result
      {:error, error} -> raise "sync: #{inspect(error)} in #{String.slice(sql, 0, 80)}"
    end
  end

  defp encode(term), do: term |> JSON.encode!() |> IO.iodata_to_binary()
  defp decode(json), do: JSON.decode!(json)
end
