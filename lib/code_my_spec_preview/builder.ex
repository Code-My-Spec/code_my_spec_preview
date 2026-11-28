defmodule CodeMySpecPreview.Builder do
  @moduledoc """
  Builds one app: checks it out, compiles it, cooks its `local/` bundle and
  writes the route manifest, then stores the output as a release.

  Each app keeps its checkout, `deps` and `_build` between builds under
  `<work_dir>/apps/<slug>/src`, so only the first build compiles every dep.

  A source is `{:git, url, token}` (the `main` branch; the token is sent as a
  header, never written into the checkout) or `{:path, dir}` (copied; for
  development and tests).

  `{:generate, url, token, app, module}` is a git source whose `main` may not
  hold an app yet: if it has no `mix.exs`, the generator (`:generator` in
  `CodeMySpecPreview.Config`) writes one into a temp dir, its files join what
  `main` has, and the result is committed and pushed to `main` before the
  build. The token must be able to write the repo.
  """

  require Logger

  alias CodeMySpecPreview.{Command, Config, Store}

  # Build caches the checkout keeps across `git clean`.
  @caches ~w(/deps /_build /local/_build)

  @doc """
  Returns `{:ok, %{release: release, warnings: [String.t()], generated: boolean}}`
  or `{:error, %{step: String.t(), output: String.t()}}`.
  """
  def build(slug, {:generate, url, token, app, module}) do
    src = Path.join([Config.get(:work_dir), "apps", slug, "src"])
    deadline = System.monotonic_time(:millisecond) + Config.get(:cold_timeout_ms)

    with :ok <- checkout({:git, url, token}, src, deadline),
         {:ok, generated?} <- maybe_generate(slug, src, token, app, module, deadline),
         {:ok, result} <- build(slug, {:git, url, token}) do
      {:ok, Map.put(result, :generated, generated?)}
    end
  end

  def build(slug, source) do
    src = Path.join([Config.get(:work_dir), "apps", slug, "src"])
    cold? = not File.dir?(Path.join(src, "_build"))
    timeout = if cold?, do: Config.get(:cold_timeout_ms), else: Config.get(:timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout

    with :ok <- checkout(source, src, deadline),
         :ok <- deps(slug, src, deadline),
         {:ok, out} <-
           step(
             "compile",
             ~w(mix do tailwind.install --if-missing + esbuild.install --if-missing + compile + llv.assets + llv.manifest),
             src,
             deadline
           ),
         # The app's CSS/JS and the local project's Wasm bundle don't depend
         # on each other, so they build side by side. The cook compiles
         # local/, so its errors are compile errors.
         {:ok, outs} <-
           parallel([
             fn -> step("assets", ~w(mix assets.build), src, deadline) end,
             fn ->
               out_dir = Path.join(src, "priv/static/assets/js/popcorn")

               step("compile", ["mix", "popcorn.cook", "--out-dir", out_dir], src, deadline,
                 cd: "local"
               )
             end
           ]),
         {:ok, files} <- timed("collect", fn -> collect(src) end) do
      routes = src |> Path.join("priv/static/llv_routes.json") |> File.read!() |> JSON.decode!()
      release = Store.publish!(slug, files, routes["routes"])

      {:ok,
       %{
         release: release,
         warnings: warnings(Enum.join([out | outs], "\n")),
         generated: false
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
  @dep_files ~w(mix.exs mix.lock local/mix.exs)

  defp deps(slug, src, deadline) do
    stamp = Path.join([Config.get(:work_dir), "apps", slug, "deps.hash"])
    hash = deps_hash(src)

    # local/ shares the app's deps/ and mix.lock.
    if File.read(stamp) == {:ok, hash} and File.dir?(Path.join(src, "deps")) do
      :ok
    else
      File.rm(stamp)

      # Hashed after the fetch: a repo without a mix.lock (a generated app)
      # gets one from deps.get, which the next checkout's clean removes, and
      # then the deps must be fetched again.
      with {:ok, _} <- step("deps.get", ~w(mix deps.get), src, deadline),
           {:ok, _} <- step("deps.get", ~w(mix deps.get), src, deadline, cd: "local") do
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

  # Runs the steps at once; the first failure (in list order) wins.
  defp parallel(steps) do
    results = steps |> Enum.map(&Task.async/1) |> Task.await_many(:infinity)

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> {:ok, Enum.map(results, fn {:ok, out} -> out end)}
      error -> error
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

  defp maybe_generate(slug, src, token, app, module, deadline) do
    if File.exists?(Path.join(src, "mix.exs")) do
      {:ok, false}
    else
      gen = Path.join([Config.get(:work_dir), "apps", slug, "generate"])
      File.rm_rf!(gen)
      File.mkdir_p!(gen)

      try do
        generate(src, gen, token, app, module, deadline)
      after
        File.rm_rf!(gen)
      end
    end
  end

  defp generate(src, gen, token, app, module, deadline) do
    generator = Config.get(:generator)
    archives = generator[:archives]
    env = if archives, do: %{"MIX_ARCHIVES" => archives}, else: %{}
    readable = if archives, do: [archives], else: []
    out = Path.join(gen, app)

    argv =
      generator[:command] ++
        [out, "--app", app, "--module", module, "--no-install", "--no-version-check"]

    # What main already has (its CI workflow) wins over the generator's.
    rsync = ~w(rsync -a --ignore-existing --exclude /.git) ++ [out <> "/", src <> "/"]
    commit = ["git"] ++ @bot ++ ~w(-c commit.gpgsign=false commit -q -m) ++ ["Generate the app"]

    with {:ok, _} <- step("generate", argv, gen, deadline, env: env, readable: readable),
         {:ok, _} <- step("generate", rsync, src, deadline, readable: [gen]),
         {:ok, _} <- step("generate", ~w(git add -A), src, deadline),
         {:ok, _} <- step("generate", commit, src, deadline),
         :ok <- push(src, token, deadline, @push_tries) do
      {:ok, true}
    end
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

  # `cd` is the app's checkout, which the build may write; `opts[:cd]` runs
  # the command in a directory under it.
  defp step(name, argv, src, deadline, opts \\ []) do
    extra_env = Keyword.get(opts, :env, %{})
    cd = if sub = opts[:cd], do: Path.join(src, sub), else: src
    env = Config.get(:build_env) |> Map.merge(%{"MIX_ENV" => "dev"}) |> Map.merge(extra_env)
    timeout = deadline - System.monotonic_time(:millisecond)
    work = Path.join(Config.get(:work_dir), "home")

    started = System.monotonic_time(:millisecond)

    result =
      Command.run(argv,
        cd: cd,
        env: env,
        timeout: max(timeout, 0),
        writable: [src, work],
        readable: Keyword.get(opts, :readable, [])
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

  # A secret never reaches the caller, even if a command echoes it.
  defp redact(out, nil), do: out

  defp redact(out, secret) do
    basic = Base.encode64("x-access-token:" <> secret)
    String.replace(out, [secret, basic], "[redacted]")
  end

  ## Output

  # priv/static is served at /, PGlite (from the llv_pglite dep) at /pglite.
  defp collect(src) do
    static = Path.join(src, "priv/static")
    pglite = Path.join(src, "deps/llv_pglite/priv/static/pglite")
    own = files_under(static)
    # What a visitor downloads: the brotli copy where the build made one.
    size =
      own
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
      files =
        Map.new(own, &{"/" <> Path.relative_to(&1, static), Store.put_file!(&1)})
        |> Map.merge(
          Map.new(
            files_under(pglite),
            &{"/pglite/" <> Path.relative_to(&1, pglite), Store.put_file!(&1)}
          )
        )

      {:ok, files}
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

    # local/ and the app compile the same files, so a warning can appear
    # twice, once with an "(app vsn)" prefix on its location.
    done
    |> close(open)
    |> Enum.reverse()
    |> Enum.uniq_by(&Regex.replace(~r/└─ \([^)]*\) /, &1, "└─ "))
  end

  defp close(done, nil), do: done
  defp close(done, lines), do: [lines |> Enum.reverse() |> Enum.join("\n") | done]
end
