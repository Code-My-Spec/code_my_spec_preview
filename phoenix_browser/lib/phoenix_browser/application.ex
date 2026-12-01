defmodule PhoenixBrowser.Application do
  @moduledoc """
  Starts before the host app (it is one of its deps), so the app is
  configured for the browser before it boots:

    * the endpoint: no listener, no origin check, and a secret key base
      (`runtime.exs` never runs in the browser);
    * each Ecto repo: Postgrex connects to PGlite in the page
      (`PhoenixBrowser.PgSocket`) over one connection.
  """
  use Application

  @impl true
  def start(_type, _args) do
    if Popcorn.JS.available?() do
      configure_endpoint()
      configure_repos()
    end

    Supervisor.start_link([PhoenixBrowser.Migrator, PhoenixBrowser.Handler], strategy: :one_for_one)
  end

  defp configure_endpoint do
    endpoint = PhoenixBrowser.endpoint()
    config = Application.get_env(otp_app(), endpoint, [])

    # Everything runs on the visitor's device, so a key in the bundle signs
    # only their own cookies.
    secret = config[:secret_key_base] || Base.encode64(:crypto.hash(:sha512, inspect(endpoint)))

    Application.put_env(
      otp_app(),
      endpoint,
      Keyword.merge(config,
        server: false,
        check_origin: false,
        code_reloader: false,
        secret_key_base: secret
      )
    )
  end

  defp configure_repos do
    for repo <- Application.get_env(otp_app(), :ecto_repos, []) do
      config = otp_app() |> Application.get_env(repo, []) |> Keyword.drop([:url, :socket_dir])

      Application.put_env(
        otp_app(),
        repo,
        Keyword.merge(config,
          hostname: "localhost",
          port: 5432,
          database: "postgres",
          username: "postgres",
          password: "postgres",
          ssl: false,
          # PGlite is one Postgres session.
          pool_size: 1,
          # The lock needs a second connection; this browser tab is the only client.
          migration_lock: false,
          socket_options: [tcp_module: PhoenixBrowser.PgSocket]
        )
      )
    end
  end

  defp otp_app, do: PhoenixBrowser.otp_app()
end
