defmodule PhoenixBrowser.Sync do
  @moduledoc """
  Makes the app's data sync, with nothing in the app's code: once the
  migrations have run, the sync is installed in the browser's database
  (`PgliteSync`) and every table that can sync is tracked. From then on the
  database records what the app's repo writes, whichever way it writes it.

  A table syncs if its primary key is one `uuid` column: two devices that
  each add a row must not give it the same id, which a counter would. The
  other tables stay on this device; `status/0` names them.

  Never synced: the migrations' own tables, and `users_tokens`, whose rows
  are sign-ins to this browser.
  """

  @local ~w(schema_migrations phoenix_browser_migrations users_tokens)

  @doc "Installs the sync in `repo`'s database and tracks its tables."
  def setup(repo) do
    query = query(repo)
    id = PgliteSync.install(query)
    %{synced: synced} = tables(repo)
    for table <- synced, do: :ok = PgliteSync.track(query, table)
    id
  end

  @doc "What each repo's database has recorded, and which tables sync."
  def status do
    for repo <- Application.get_env(PhoenixBrowser.otp_app(), :ecto_repos, []) do
      Map.merge(%{repo: inspect(repo), sync: PgliteSync.status(query(repo))}, tables(repo))
    end
  end

  @doc "`%{synced: [table], local: [%{table, reason}]}` for `repo`'s tables."
  def tables(repo) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        repo,
        """
        select c.relname,
               (select array_agg(format_type(a.atttypid, a.atttypmod))
                from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
                where i.indrelid = c.oid and i.indisprimary)
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relkind = 'r' and c.relname not like 'sync\\_%'
        order by c.relname
        """,
        [],
        log: false
      )

    {synced, local} =
      rows
      |> Enum.reject(fn [table, _] -> table in @local end)
      |> Enum.split_with(fn [_, key] -> key == ["uuid"] end)

    %{
      synced: Enum.map(synced, &hd/1),
      local: for([table, key] <- local, do: %{table: table, reason: reason(key)})
    }
  end

  defp reason(nil), do: "no primary key"
  defp reason([type]), do: "its primary key is #{type}, not uuid"
  defp reason(_several), do: "its primary key is more than one column"

  defp query(repo), do: fn sql, params -> Ecto.Adapters.SQL.query(repo, sql, params, log: false) end
end
