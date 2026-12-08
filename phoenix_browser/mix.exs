defmodule PhoenixBrowser.MixProject do
  use Mix.Project

  def project do
    [
      app: :phoenix_browser,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {PhoenixBrowser.Application, []}]
  end

  # PHOENIX_BROWSER_POPCORN_PATH points at a local Popcorn checkout.
  defp popcorn do
    case System.get_env("PHOENIX_BROWSER_POPCORN_PATH") do
      nil -> {:popcorn, "1.0.2"}
      path -> {:popcorn, path: path}
    end
  end

  # The sync that runs inside the app's database: pglite_sync/ here is a copy
  # of the pglite_sync repo at 13105d1 (copy it again to update), so a build
  # needs nothing outside this directory. PHOENIX_BROWSER_PGLITE_SYNC_PATH
  # points at a checkout elsewhere.
  defp pglite_sync do
    {:pglite_sync, path: System.get_env("PHOENIX_BROWSER_PGLITE_SYNC_PATH") || "pglite_sync"}
  end

  defp deps do
    [
      popcorn(),
      pglite_sync(),
      {:phoenix, "~> 1.8"},
      {:plug, "~> 1.16"},
      {:ecto_sql, "~> 3.10", optional: true}
    ]
  end
end
