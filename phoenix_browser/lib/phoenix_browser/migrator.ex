defmodule PhoenixBrowser.Migrator do
  @moduledoc """
  Brings the browser's database up to date before the app's first request.

  `mix phoenix_browser.build` compiles the app's migrations into the bundle
  (Popcorn can't load `.exs` files), as `PhoenixBrowser.Migrations.Compiled`.
  The first call to `ready/0` runs any that haven't run in this browser; it
  can't happen at boot, because the database answers through the page, which
  isn't listening until the BEAM has started.
  """
  use GenServer
  require Logger

  @compiled PhoenixBrowser.Migrations.Compiled

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Returns once the database is migrated."
  def ready, do: GenServer.call(__MODULE__, :ready, :infinity)

  @doc "Migrates again on the next `ready/0`: a hot reload may bring new migrations."
  def pending, do: GenServer.call(__MODULE__, :pending)

  @impl true
  def init(nil), do: {:ok, :pending}

  @impl true
  def handle_call(:ready, _from, :pending) do
    {:reply, :ok, migrate()}
  end

  def handle_call(:ready, _from, :done), do: {:reply, :ok, :done}
  def handle_call(:pending, _from, _state), do: {:reply, :ok, :pending}

  defp migrate do
    if Code.ensure_loaded?(@compiled) do
      for {repo, migrations} <- apply(@compiled, :all, []) do
        migrate(repo, migrations)
        sync(repo)
      end
    end

    :done
  rescue
    error ->
      Logger.error("Migrations failed: " <> Exception.format(:error, error, __STACKTRACE__))
      :done
  end

  # After the migrations: the tables they made are what syncs. An app still
  # runs if this fails, only on this device alone.
  defp sync(repo) do
    PhoenixBrowser.Sync.setup(repo)
  rescue
    error -> Logger.error("Sync setup failed: " <> Exception.format(:error, error, __STACKTRACE__))
  end

  # Each migration carries a fingerprint of its code. If one that already ran
  # here was edited or removed, the old data can't be trusted to match the
  # new schema: start over with an empty database and run them all.
  defp migrate(repo, migrations) do
    query!(repo, "CREATE TABLE IF NOT EXISTS phoenix_browser_migrations (version bigint PRIMARY KEY, fingerprint text NOT NULL)")
    current = Map.new(migrations, fn {v, _mod, fp} -> {v, fp} end)
    applied = applied(repo)

    if Enum.any?(applied, fn {v, fp} -> current[v] != fp end) do
      Logger.info("#{inspect(repo)}: a migration changed since it ran here; starting with a fresh database")
      query!(repo, "DROP SCHEMA public CASCADE")
      query!(repo, "CREATE SCHEMA public")
      query!(repo, "CREATE TABLE phoenix_browser_migrations (version bigint PRIMARY KEY, fingerprint text NOT NULL)")
    end

    to_run = for {v, mod, _} <- migrations, do: {v, mod}
    ran = Ecto.Migrator.run(repo, to_run, :up, all: true, log: :debug)

    for v <- ran do
      query!(repo, "INSERT INTO phoenix_browser_migrations VALUES ($1, $2) ON CONFLICT (version) DO UPDATE SET fingerprint = EXCLUDED.fingerprint", [v, current[v]])
    end

    if ran != [], do: Logger.info("#{inspect(repo)}: ran migrations #{inspect(ran)}")
  end

  # Versions that ran here, with the fingerprint each ran with (nil if
  # unknown, which counts as changed).
  defp applied(repo) do
    %{rows: rows} =
      query!(repo, """
      SELECT m.version, f.fingerprint FROM schema_migrations m
      LEFT JOIN phoenix_browser_migrations f USING (version)
      """)

    Map.new(rows, fn [v, fp] -> {v, fp} end)
  rescue
    # No schema_migrations yet: nothing has run.
    _ in Postgrex.Error -> %{}
  end

  defp query!(repo, sql, params \\ []), do: Ecto.Adapters.SQL.query!(repo, sql, params, log: false)
end
