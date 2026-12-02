defmodule Mix.Tasks.PhoenixBrowser.Build do
  @shortdoc "Builds the app as static files that run it in the browser"
  @moduledoc """
  Builds the app into a directory of static files: a host page that runs the
  whole app (BEAM and all) in the visitor's browser, with no server.

      MIX_ENV=prod mix phoenix_browser.build --out-dir dist

  Runs `assets.deploy` if the project has it, then `popcorn.cook`. Serve the
  directory with `Cross-Origin-Opener-Policy: same-origin` and
  `Cross-Origin-Embedder-Policy: require-corp`, and answer unknown paths with
  `index.html`.
  """
  use Mix.Task

  @pglite Path.expand("../../../pglite", __DIR__)

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [out_dir: :string])
    out = Path.expand(opts[:out_dir] || "dist")

    if Mix.env() != :prod do
      Mix.shell().info([:yellow, "Building with MIX_ENV=#{Mix.env()}; prod is recommended."])
    end

    # Assets may import CSS that colocated components generate while compiling.
    Mix.Task.run("compile")
    if Mix.Project.config()[:aliases][:"assets.deploy"], do: Mix.Task.run("assets.deploy")

    compile_target()
    compile_migrations()
    replace_hashers()

    File.rm_rf!(out)
    Mix.Task.run("popcorn.cook", ["--out-dir", Path.join(out, "__popcorn")])

    static = Application.app_dir(:phoenix_browser, "priv/static")

    for file <- ["index.html", "__host.js", "__sw.js", "__pg.js"] do
      File.cp!(Path.join(static, file), Path.join(out, file))
    end

    # PGlite runs in a worker the page starts; it isn't part of the BEAM image.
    File.cp_r!(@pglite, Path.join(out, "__pglite"))

    Mix.shell().info("Built #{out}")
  end

  # Records which app and endpoint to serve (PhoenixBrowser.Target), so the
  # app needs no config for this: the project's app, and its one endpoint.
  defp compile_target do
    app = Mix.Project.config()[:app]
    Application.load(app)
    {:ok, modules} = :application.get_key(app, :modules)

    endpoint =
      Application.get_env(:phoenix_browser, :endpoint) ||
        case Enum.filter(modules, &endpoint?/1) do
          [endpoint] -> endpoint
          [] -> Mix.raise("No Phoenix endpoint in #{app}")
          many -> Mix.raise("#{app} has several endpoints (#{inspect(many)}): set config :phoenix_browser, endpoint: ...")
        end

    write_module(PhoenixBrowser.Target, quote do
      def otp_app, do: unquote(app)
      def endpoint, do: unquote(endpoint)
    end)
  end

  defp endpoint?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__sockets__, 0) and
      function_exported?(module, :config, 1)
  end

  defp write_module(name, body, app \\ :phoenix_browser) do
    # The last build wrote one too.
    Code.put_compiler_option(:ignore_module_conflict, true)
    [{^name, beam}] = Code.compile_quoted(quote(do: defmodule(unquote(name), do: unquote(body))))
    File.write!(Path.join(Application.app_dir(app, "ebin"), "#{name}.beam"), beam)
  end

  # bcrypt_elixir and argon2_elixir are NIFs, which can't load in the
  # browser: their modules are swapped for ones on PhoenixBrowser.Hash.
  defp replace_hashers do
    for {app, module} <- [bcrypt_elixir: Bcrypt, argon2_elixir: Argon2],
        Application.load(app) in [:ok, {:error, {:already_loaded, app}}],
        Code.ensure_loaded?(Comeonin) do
      write_module(module, PhoenixBrowser.Hash.stand_in(), app)
      Mix.shell().info("#{inspect(module)} hashes with PBKDF2 in the browser (NIFs can't load there)")
    end
  end

  # Compiles each repo's migrations into phoenix_browser's ebin, with
  # PhoenixBrowser.Migrations.Compiled listing them: `all/0` returns
  # `[{repo, [{version, module, fingerprint}]}]` for PhoenixBrowser.Migrator.
  defp compile_migrations do
    app = Mix.Project.config()[:app]
    ebin = Application.app_dir(:phoenix_browser, "ebin")

    # Remove what the last build wrote, in case a migration was deleted.
    manifest = Path.join(Mix.Project.build_path(), "phoenix_browser_migrations")

    with {:ok, names} <- File.read(manifest) do
      for name <- String.split(names, "\n", trim: true), do: File.rm(Path.join(ebin, name))
    end

    repos =
      for repo <- Application.get_env(app, :ecto_repos, []) do
        priv = Application.get_env(app, repo, [])[:priv] || "priv/#{repo |> Module.split() |> List.last() |> Macro.underscore()}"

        migrations =
          for file <- Path.wildcard(Path.join([priv, "migrations", "*.exs"])) |> Enum.sort() do
            {version, _} = Integer.parse(Path.basename(file))
            [{module, beam}] = Code.compile_file(file)
            File.write!(Path.join(ebin, "#{module}.beam"), beam)
            {version, module, fingerprint(File.read!(file))}
          end

        {repo, migrations}
      end

    write_module(PhoenixBrowser.Migrations.Compiled, quote do
      def all, do: unquote(Macro.escape(repos))
    end)

    written = for {_, migrations} <- repos, {_, module, _} <- migrations, do: "#{module}.beam\n"
    File.write!(manifest, written)
    count = repos |> Enum.map(fn {_, m} -> length(m) end) |> Enum.sum()
    Mix.shell().info("Compiled #{count} migration(s) into the bundle")
  end

  # A hash of the migration's code with formatting, comments and line
  # numbers stripped, so only a real change counts as an edit.
  defp fingerprint(source) do
    source
    |> Code.string_to_quoted!()
    |> Macro.prewalk(&Macro.update_meta(&1, fn _ -> [] end))
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end
end
