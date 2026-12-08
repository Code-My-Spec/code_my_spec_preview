defmodule PgliteSync.MixProject do
  use Mix.Project

  def project do
    [
      app: :pglite_sync,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Only the tests talk to a database themselves.
      {:postgrex, "~> 0.20", only: :test}
    ]
  end
end
