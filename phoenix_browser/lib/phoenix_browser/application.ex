defmodule PhoenixBrowser.Application do
  @moduledoc """
  Starts before the host app (it is one of its deps), so the app is
  configured for the browser before it boots:

    * the endpoint: no listener, no origin check, and a secret key base
      (`runtime.exs` never runs in the browser);
    * each Ecto repo: Postgrex connects to PGlite in the page
      (`PhoenixBrowser.PgSocket`) over one connection;
    * each Swoosh mailer: delivers to `PhoenixBrowser.Mailbox`, read at
      `/dev/mailbox`, so sign-up and magic-link emails can be opened.
  """
  use Application

  @impl true
  def start(_type, _args) do
    if Popcorn.JS.available?() do
      configure_endpoint()
      configure_repos()
      configure_mailers()
    end

    mailbox = if PhoenixBrowser.Mailbox.available?(), do: [PhoenixBrowser.Mailbox], else: []

    Supervisor.start_link(
      mailbox ++ [PhoenixBrowser.Migrator, PhoenixBrowser.Sync.Carrier, PhoenixBrowser.Handler],
      strategy: :one_for_one
    )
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

  # Any app config with a Swoosh adapter is a mailer. Whatever it would send
  # through in production (runtime.exs never runs here), it goes to the mailbox.
  defp configure_mailers do
    if PhoenixBrowser.Mailbox.available?() do
      for {key, config} <- Application.get_all_env(otp_app()),
          Keyword.keyword?(config),
          swoosh_adapter?(config[:adapter]) do
        Application.put_env(
          otp_app(),
          key,
          Keyword.merge(config,
            adapter: Swoosh.Adapters.Local,
            storage_driver: PhoenixBrowser.Mailbox
          )
        )
      end
    end
  end

  defp swoosh_adapter?(adapter) when is_atom(adapter) and adapter not in [nil, true, false],
    do: String.starts_with?(Atom.to_string(adapter), "Elixir.Swoosh.Adapters.")

  defp swoosh_adapter?(_), do: false

  defp otp_app, do: PhoenixBrowser.otp_app()
end
