defmodule CodeMySpecPreview.Builder do
  @moduledoc """
  Builds one app: checks it out, adds `phoenix_browser` to its deps (in the
  checkout only), and runs `mix phoenix_browser.build`, which turns the
  regular Phoenix app into static files that run it whole in the browser
  (the BEAM on Popcorn, its repos on PGlite). The output is stored as a
  release.

  Each app keeps its checkout, `deps` and `_build` between builds under
  `<work_dir>/apps/<slug>/src`, so only the first build compiles every dep.

  `{:synced, sync_url, source}` builds `source` to sync through that platform
  instead of the configured one (`CodeMySpecPreview.Config`, `:sync_urls`).

  A source is `{:git, url, token}` (the `main` branch; the token is sent as a
  header, never written into the checkout) or `{:path, dir}` (copied; for
  development and tests).

  `{:generate, url, token, app, module, stack}` is a git source whose `main`
  may not hold an app yet: if it has no `mix.exs`, the stack's generator
  (`:generator` in `CodeMySpecPreview.Config`) writes one into a temp dir, its files join what
  `main` has, and the result is committed and pushed to `main` before the
  build. The token must be able to write the repo.

  `deps.get`, compile and build run with the checkout mounted at one path
  in the sandbox (`/build/app`), whatever the app. Compiled files and Mix's
  manifests hold that path, so they are the same bytes for the same code
  in every app: the runtime bundles can be shared between apps (see
  `CodeMySpecPreview.Shared`) and a first build can start from the
  template's compiled deps (see `build_seed/0`).
  """

  require Logger

  alias CodeMySpecPreview.{Command, Config, Sandbox, Shared, Store}

  # Where the checkout is mounted in the sandbox for deps.get, compile and
  # build.
  @mount "/build/app"
  @dist "_build/preview_dist"
  @compile_argv ~w(mix do tailwind.install --if-missing + esbuild.install --if-missing + compile)

  # Build caches the checkout keeps across `git clean`.
  @caches ~w(/deps /_build)

  @doc """
  Returns `{:ok, %{release: release, warnings: [String.t()], generated: boolean}}`
  or `{:error, %{step: String.t(), output: String.t()}}`.
  """
  def build(slug, {:synced, sync_url, source}), do: build(slug, source, sync_url)
  def build(slug, source), do: build(slug, source, Config.sync_url())

  defp build(slug, {:generate, url, token, app, module, stack}, sync_url) do
    src = Path.join([Config.get(:work_dir), "apps", slug, "src"])
    deadline = System.monotonic_time(:millisecond) + Config.get(:cold_timeout_ms)

    with :ok <- checkout({:git, url, token}, src, deadline),
         {:ok, generated?} <- maybe_generate(slug, src, token, {app, module, stack}, deadline),
         {:ok, result} <- build_checked_out(slug, src, deadline, sync_url) do
      {:ok, Map.put(result, :generated, generated?)}
    end
  end

  defp build(slug, source, sync_url) do
    src = Path.join([Config.get(:work_dir), "apps", slug, "src"])
    timeout = if cold?(src), do: Config.get(:cold_timeout_ms), else: Config.get(:timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout

    with :ok <- checkout(source, src, deadline) do
      build_checked_out(slug, src, deadline, sync_url)
    end
  end

  # The checkout's clean keeps _build, so this is the same before and after.
  defp cold?(src), do: not File.dir?(Path.join(src, "_build"))

  defp build_checked_out(slug, src, deadline, sync_url) do
    cold? = cold?(src)
    dist = Path.join(src, @dist)

    with :ok <- add_phoenix_browser(src),
         :ok <- deps(slug, src, deadline),
         :ok <- if(cold?, do: timed("seed", fn -> seed(src) end), else: :ok),
         {:ok, out} <- step("compile", @compile_argv, src, deadline, mount: true),
         {:ok, build_out} <-
           step("build", build_argv(slug, sync_url), src, deadline, mount: true),
         :ok <- timed("share", fn -> Shared.rewrite!(dist) end),
         {:ok, files} <- timed("collect", fn -> collect(dist) end) do
      release = Store.publish!(slug, files, [])

      {:ok,
       %{
         release: release,
         warnings: warnings(out <> "\n" <> build_out),
         generated: false
       }}
    end
  end

  ## Seed

  @seed_app "seed_app"
  # Bumped when what a seed holds changes.
  @seed_version "2"

  @doc """
  Builds the seed: a fresh app from the generator, its deps fetched, compiled
  and built for the browser at the sandbox's mount, kept at `<work_dir>/seed/ready`. An
  app's first build copies in the compiled deps it shares with the seed
  instead of compiling them (Mix still recompiles any whose version or
  compile-time config differs). Run once at boot; skipped when the seed
  already matches the generator, phoenix_browser, Elixir and OTP.

  Only this server's own template seeds builds, never an app's build: a
  seed's files end up in every new app.

  Returns `:ok`, `:skipped` or `{:error, %{step, output}}`.
  """
  def build_seed do
    if Config.get(:seed) and Sandbox.mounts?() do
      root = Path.join(Config.get(:work_dir), "seed")
      next = Path.join(root, "next")
      src = Path.join(next, @seed_app)
      ready = Path.join(root, "ready")
      deadline = System.monotonic_time(:millisecond) + Config.get(:cold_timeout_ms)
      File.rm_rf!(next)
      File.mkdir_p!(next)

      with {:ok, _} <- run_generator(src, {@seed_app, "SeedApp", :phoenix}, next, deadline),
           :ok <- add_phoenix_browser(src),
           {:ok, _} <- step("seed", ~w(mix deps.get), src, deadline, mount: true),
           key = seed_key(src),
           false <- File.read(Path.join(ready, "seed.key")) == {:ok, key},
           {:ok, _} <- step("seed", @compile_argv, src, deadline, mount: true),
           # Popcorn caches the OTP apps it compiles for the browser in its
           # own _build dir, on the first build.
           {:ok, _} <-
             step("seed", ["mix", "phoenix_browser.build", "--out-dir", @dist], src, deadline,
               mount: true
             ) do
        File.rm_rf!(Path.join(src, @dist))
        File.write!(Path.join(src, "seed.key"), key)

        :global.trans({__MODULE__.Seed, self()}, fn ->
          File.rm_rf!(ready)
          File.rename!(src, ready)
        end)

        File.rm_rf!(next)
        Logger.info("seed built")
        :ok
      else
        true ->
          File.rm_rf!(next)
          :ok

        {:error, error} = result ->
          Logger.error("seed failed at #{error.step}: #{String.slice(error.output, -2000, 2000)}")
          result
      end
    else
      :skipped
    end
  end

  defp seed_key(src) do
    pb = Config.get(:phoenix_browser)

    [
      @seed_version,
      File.read!(Path.join(src, "mix.exs")),
      read_or_empty(Path.join(src, "mix.lock")),
      read_or_empty(Path.join(pb, "mix.exs")),
      read_or_empty(Path.join(pb, "mix.lock")),
      System.version(),
      System.otp_release()
    ]
    |> Enum.map(&[&1, 0])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Before an app's first compile: each dep the seed compiled that the app
  # fetched as the same Hex package (the same `.hex`), and phoenix_browser
  # (the same path in every build), plus the tailwind and esbuild binaries.
  # A dep's checkout comes too: rebar and Make deps build into it (brotli's
  # NIF). The app's own code is never seeded.
  defp seed(src) do
    ready = Path.join([Config.get(:work_dir), "seed", "ready"])

    if Config.get(:seed) and Sandbox.mounts?() do
      :global.trans({__MODULE__.Seed, self()}, fn ->
        if File.dir?(ready), do: copy_seed(ready, src)
      end)
    end

    :ok
  end

  defp copy_seed(ready, src) do
    lib = "_build/prod/lib"

    deps =
      for dep <- ls(Path.join(src, "deps")),
          hex = Path.join(["deps", dep, ".hex"]),
          File.read(Path.join(ready, hex)) == File.read(Path.join(src, hex)),
          match?({:ok, _}, File.read(Path.join(src, hex))),
          File.dir?(Path.join([ready, lib, dep])),
          not File.exists?(Path.join([src, lib, dep])) do
        dep
      end

    pb =
      if File.dir?(Path.join([ready, lib, "phoenix_browser"])), do: ["phoenix_browser"], else: []

    tools =
      Path.wildcard(Path.join(ready, "_build/{tailwind,esbuild}-*"))
      |> Enum.map(&Path.relative_to(&1, ready))

    copies =
      Enum.flat_map(deps, &["deps/" <> &1, Path.join(lib, &1)]) ++
        Enum.map(pb, &Path.join(lib, &1)) ++ tools

    for rel <- copies, to = Path.join(src, rel), rel =~ ~r/^deps\// or not File.exists?(to) do
      File.rm_rf!(to)
      File.mkdir_p!(Path.dirname(to))
      {_, 0} = System.cmd("cp", ["-a", Path.join(ready, rel), to])
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  # The start of mix.exs's deps list: `defp deps do [` or `defp deps, do: [`.
  @deps_list ~r/defp deps(,\s*do:|\s+do)\s*\[/

  # The app as generated knows nothing of the browser build: the dep is
  # added to the checkout's mix.exs, which the next checkout restores.
  # With a sync platform configured, the app's data syncs through it, as
  # the app with this slug there.
  defp build_argv(slug, sync_url) do
    sync =
      case sync_url do
        nil -> []
        url -> ["--sync-url", url, "--sync-app", slug]
      end

    ["mix", "phoenix_browser.build", "--out-dir", @dist] ++ sync
  end

  defp add_phoenix_browser(src) do
    mix = Path.join(src, "mix.exs")
    dep = "{:phoenix_browser, path: #{inspect(Config.get(:phoenix_browser))}},"
    source = File.read!(mix)

    cond do
      source =~ "{:phoenix_browser," ->
        :ok

      source =~ @deps_list ->
        source = Regex.replace(@deps_list, source, &(&1 <> "\n      " <> dep), global: false)

        File.write!(mix, source)

      true ->
        {:error,
         %{
           step: "deps.get",
           output: "mix.exs has no `defp deps do [ ... ]` to add phoenix_browser to."
         }}
    end
  end

  defp timed(name, fun) do
    {us, result} = :timer.tc(fun)
    Logger.info("build step #{name}: #{div(us, 1000)}ms")
    result
  end

  ## Dependencies

  # `deps.get` asks Hex and GitHub every time, which costs seconds, so it
  # only runs when the deps could have changed: when a mix.exs or mix.lock
  # differs from the last successful fetch.
  @dep_files ~w(mix.exs mix.lock)

  defp deps(slug, src, deadline) do
    stamp = Path.join([Config.get(:work_dir), "apps", slug, "deps.hash"])
    hash = deps_hash(src)

    if File.read(stamp) == {:ok, hash} and File.dir?(Path.join(src, "deps")) do
      :ok
    else
      File.rm(stamp)

      # Hashed after the fetch: a repo without a mix.lock (a generated app)
      # gets one from deps.get, which the next checkout's clean removes, and
      # then the deps must be fetched again.
      with {:ok, _} <- step("deps.get", ~w(mix deps.get), src, deadline, mount: true) do
        File.write!(stamp, deps_hash(src))
      end
    end
  end

  defp deps_hash(src) do
    @dep_files
    |> Enum.map(&[&1, 0, read_or_empty(Path.join(src, &1)), 0])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp read_or_empty(path) do
    case File.read(path) do
      {:ok, data} -> data
      _ -> ""
    end
  end

  ## Checkout

  defp checkout({:path, dir}, src, deadline) do
    if Config.get(:allow_path_sources) do
      File.mkdir_p!(src)
      excludes = Enum.flat_map(@caches ++ ~w(/.git /priv/static/assets), &["--exclude", &1])
      args = ["rsync", "-a", "--delete"] ++ excludes ++ [Path.expand(dir) <> "/", src <> "/"]
      run_ok("checkout", args, src, deadline, %{}, readable: [Path.expand(dir)])
    else
      {:error, %{step: "checkout", output: "Path sources are disabled on this server."}}
    end
  end

  defp checkout({:git, url, token}, src, deadline) do
    git_env = git_env(token)

    if File.dir?(Path.join(src, ".git")) do
      clean = ["git", "clean", "-ffdx"] ++ Enum.flat_map(@caches, &["-e", &1])

      with :ok <-
             run_ok("checkout", ~w(git remote set-url origin) ++ [url], src, deadline, git_env,
               secret: token
             ),
           :ok <-
             run_ok("checkout", ~w(git fetch --depth 1 origin main), src, deadline, git_env,
               secret: token
             ),
           :ok <- run_ok("checkout", ~w(git reset --hard FETCH_HEAD), src, deadline, git_env) do
        run_ok("checkout", clean, src, deadline, git_env)
      end
    else
      parent = Path.dirname(src)
      File.mkdir_p!(parent)
      args = ~w(git clone --depth 1 --branch main) ++ [url, src]
      run_ok("checkout", args, parent, deadline, git_env, secret: token)
    end
  end

  # The token travels as an HTTP header set through the environment, so git
  # never writes it into .git/config.
  defp git_env(token) do
    %{
      "GIT_TERMINAL_PROMPT" => "0",
      "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "http.extraHeader",
      "GIT_CONFIG_VALUE_0" => "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)
    }
  end

  defp run_ok(name, argv, cd, deadline, extra_env, opts \\ []) do
    with {:ok, _} <- step(name, argv, cd, deadline, [env: extra_env] ++ opts), do: :ok
  end

  ## Generate

  @push_tries 4
  @bot ["-c", "user.name=CodeMySpec", "-c", "user.email=bot@codemyspec.com"]

  defp maybe_generate(slug, src, token, names, deadline) do
    if File.exists?(Path.join(src, "mix.exs")) do
      {:ok, false}
    else
      gen = Path.join([Config.get(:work_dir), "apps", slug, "generate"])
      File.rm_rf!(gen)
      File.mkdir_p!(gen)

      try do
        generate(src, gen, token, names, deadline)
      after
        File.rm_rf!(gen)
      end
    end
  end

  defp generate(src, gen, token, {app, _module, _stack} = names, deadline) do
    out = Path.join(gen, app)

    # What main already has (its CI workflow) wins over the generator's.
    rsync = ~w(rsync -a --ignore-existing --exclude /.git) ++ [out <> "/", src <> "/"]
    commit = ["git"] ++ @bot ++ ~w(-c commit.gpgsign=false commit -q -m) ++ ["Generate the app"]

    with {:ok, _} <- run_generator(out, names, gen, deadline),
         {:ok, _} <- step("generate", rsync, src, deadline, readable: [gen]),
         # The app's Dockerfile copies mix.lock, so a repo pushed without one
         # cannot be deployed: the generator runs with --no-install.
         {:ok, _} <- step("lock", lock_command(), src, deadline, mount: true),
         {:ok, _} <- step("generate", ~w(git add -A), src, deadline),
         {:ok, _} <- step("generate", commit, src, deadline),
         :ok <- push(src, token, deadline, @push_tries) do
      {:ok, true}
    end
  end

  # Phoenix apps come from `:command` (`mix cms.new`), Ash apps from
  # `:ash_command` (`mix cms_ash.new`); both archives sit in `:archives`.
  defp lock_command, do: Config.get(:generator)[:lock] || ~w(mix deps.get)

  defp run_generator(out, {app, module, stack}, cd, deadline) do
    generator = Config.get(:generator)
    command = if stack == :ash, do: generator[:ash_command], else: generator[:command]
    archives = generator[:archives]
    env = if archives, do: %{"MIX_ARCHIVES" => archives}, else: %{}
    readable = if archives, do: [archives], else: []

    argv =
      command ++
        [
          out,
          "--app",
          app,
          "--module",
          module,
          "--binary-id",
          "--no-install",
          "--no-version-check"
        ]

    step("generate", argv, cd, deadline, env: env, readable: readable)
  end

  # The project's agent may push to main while the app is generated. Then
  # the push is rejected: the commit is rebased onto the new main (main's
  # side wins any conflict, as its files win above) and pushed again.
  defp push(src, token, deadline, tries) do
    env = git_env(token)
    push = ~w(git push origin HEAD:refs/heads/main)

    case step("push", push, src, deadline, env: env, secret: token) do
      {:ok, _} ->
        :ok

      {:error, _} = error when tries <= 1 ->
        error

      {:error, _} = error ->
        rebase = ["git"] ++ @bot ++ ~w(-c commit.gpgsign=false rebase -X ours FETCH_HEAD)

        with {:ok, _} <-
               step("push", ~w(git fetch origin main), src, deadline, env: env, secret: token),
             {:ok, _} <- step("push", rebase, src, deadline) do
          push(src, token, deadline, tries - 1)
        else
          _ ->
            step("push", ~w(git rebase --abort), src, deadline)
            error
        end
    end
  end

  ## Steps

  # `src` is the app's checkout, which the build may write and runs in. The
  # build is prod: dev's code reloader and live reload can't run in the
  # browser.
  defp step(name, argv, src, deadline, opts \\ []) do
    home = home(src)
    File.mkdir_p!(home)
    extra_env = Keyword.get(opts, :env, %{})

    env =
      Config.get(:build_env)
      |> Map.merge(%{"MIX_ENV" => "prod", "HOME" => home})
      |> Map.merge(extra_env)

    timeout = deadline - System.monotonic_time(:millisecond)

    started = System.monotonic_time(:millisecond)

    result =
      Command.run(argv,
        cd: src,
        env: env,
        timeout: max(timeout, 0),
        writable: [home],
        readable: Keyword.get(opts, :readable, []) ++ toolchain(env),
        mount_at: if(opts[:mount], do: @mount)
      )

    took = System.monotonic_time(:millisecond) - started
    Logger.info("build step #{name} (#{Enum.join(Enum.take(argv, 2), " ")}): #{took}ms")

    case result do
      {:ok, out} ->
        {:ok, out}

      {:error, {:exit, status, out}} ->
        {:error, %{step: name, output: redact(out, opts[:secret]) <> "\n(exit status #{status})"}}

      {:error, {:timeout, out}} ->
        {:error,
         %{
           step: name,
           output: redact(out, opts[:secret]) <> "\n(build stopped: over its time limit)"
         }}
    end
  end

  @doc """
  The home dir of the build that runs in `dir`: one per app
  (`<work_dir>/apps/<slug>/home`), and one for the seed. An app's build runs
  its own code, which may write anything into its home (a `.gitconfig`, a
  Mix archive): a home shared between apps would run one app's code in the
  next app's build, next to that app's token. Hex and rebar come from the
  read-only `MIX_HOME` in `:build_env` instead.
  """
  def home(dir) do
    work = Config.get(:work_dir)

    case dir |> Path.relative_to(work) |> Path.split() do
      ["apps", slug | _] -> Path.join([work, "apps", slug, "home"])
      ["seed" | _] -> Path.join([work, "seed", "home"])
    end
  end

  # phoenix_browser, and a local Popcorn checkout if the env points at one.
  defp toolchain(env) do
    [Config.get(:phoenix_browser) | List.wrap(env["PHOENIX_BROWSER_POPCORN_PATH"])]
  end

  # A secret never reaches the caller, even if a command echoes it.
  defp redact(out, nil), do: out

  defp redact(out, secret) do
    basic = Base.encode64("x-access-token:" <> secret)
    String.replace(out, [secret, basic], "[redacted]")
  end

  ## Output

  # The build's output is served at /.
  defp collect(dist) do
    all = files_under(dist)
    # What a visitor downloads: the brotli copy where the build made one.
    size =
      all
      |> Enum.reject(&compressed?/1)
      |> Enum.map(&File.stat!(if File.exists?(&1 <> ".br"), do: &1 <> ".br", else: &1).size)
      |> Enum.sum()

    max = Config.get(:max_output_bytes)

    if size > max do
      {:error,
       %{
         step: "output",
         output:
           "The app's files add up to #{mb(size)}, over the #{mb(max)} a preview may send (brotli-compressed where possible)."
       }}
    else
      {:ok, Map.new(all, &{"/" <> Path.relative_to(&1, dist), Store.put_file!(&1)})}
    end
  end

  defp files_under(dir),
    do: Path.wildcard(Path.join(dir, "**"), match_dot: false) |> Enum.filter(&File.regular?/1)

  defp compressed?(path), do: Path.extname(path) in ~w(.br .gz)

  defp mb(bytes), do: "#{Float.round(bytes / 1_000_000, 1)}MB"

  # Each compiler warning: its "warning:" line through the "└─ file:line"
  # that ends it (or the next blank line).
  @doc false
  def warnings(output) do
    {done, open} =
      output
      |> String.split("\n")
      |> Enum.reduce({[], nil}, fn line, {done, open} ->
        cond do
          line |> String.trim_leading() |> String.starts_with?("warning:") ->
            {close(done, open), [line]}

          open == nil ->
            {done, nil}

          String.trim(line) == "" ->
            {close(done, open), nil}

          String.contains?(line, "└─") ->
            {close(done, [line | open]), nil}

          true ->
            {done, [line | open]}
        end
      end)

    # A warning can appear twice, once with an "(app vsn)" prefix on its
    # location (an umbrella or path dep compiled twice).
    done
    |> close(open)
    |> Enum.reverse()
    |> Enum.uniq_by(&Regex.replace(~r/└─ \([^)]*\) /, &1, "└─ "))
  end

  defp close(done, nil), do: done
  defp close(done, lines), do: [lines |> Enum.reverse() |> Enum.join("\n") | done]
end
