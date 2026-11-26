defmodule CodeMySpecPreview.Builder do
  @moduledoc """
  Builds one app: checks it out, compiles it, cooks its `local/` bundle and
  writes the route manifest, then stores the output as a release.

  Each app keeps its checkout, `deps` and `_build` between builds under
  `<work_dir>/apps/<slug>/src`, so only the first build compiles every dep.

  A source is `{:git, url, token}` (the `main` branch; the token is sent as a
  header, never written into the checkout) or `{:path, dir}` (copied; for
  development and tests).
  """

  alias CodeMySpecPreview.{Command, Config, Store}

  # Build caches the checkout keeps across `git clean`.
  @caches ~w(/deps /_build /local/_build)

  @doc """
  Returns `{:ok, %{release: release, warnings: [String.t()]}}` or
  `{:error, %{step: String.t(), output: String.t()}}`.
  """
  def build(slug, source) do
    src = Path.join([Config.get(:work_dir), "apps", slug, "src"])
    cold? = not File.dir?(Path.join(src, "_build"))
    timeout = if cold?, do: Config.get(:cold_timeout_ms), else: Config.get(:timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout

    with :ok <- checkout(source, src, deadline),
         {:ok, _} <- step("deps.get", ~w(mix deps.get), src, deadline),
         # One step: the tool installs compile the app first, so a compile
         # error is reported as "compile" either way.
         {:ok, out} <-
           step(
             "compile",
             ~w(mix do tailwind.install --if-missing + esbuild.install --if-missing + compile + assets.build + llv.build + llv.manifest),
             src,
             deadline
           ),
         {:ok, files} <- collect(src) do
      routes = src |> Path.join("priv/static/llv_routes.json") |> File.read!() |> JSON.decode!()
      release = Store.publish!(slug, files, routes["routes"])
      {:ok, %{release: release, warnings: warnings(out)}}
    end
  end

  ## Checkout

  defp checkout({:path, dir}, src, deadline) do
    if Config.get(:allow_path_sources) do
      File.mkdir_p!(src)
      excludes = Enum.flat_map(@caches ++ ~w(/.git /priv/static/assets), &["--exclude", &1])
      args = ["rsync", "-a", "--delete"] ++ excludes ++ [Path.expand(dir) <> "/", src <> "/"]
      run_ok("checkout", args, src, deadline, %{})
    else
      {:error, %{step: "checkout", output: "Path sources are disabled on this server."}}
    end
  end

  defp checkout({:git, url, token}, src, deadline) do
    git_env = %{
      "GIT_TERMINAL_PROMPT" => "0",
      "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "http.extraHeader",
      "GIT_CONFIG_VALUE_0" => "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)
    }

    if File.dir?(Path.join(src, ".git")) do
      clean = ["git", "clean", "-ffdx"] ++ Enum.flat_map(@caches, &["-e", &1])

      with :ok <-
             run_ok("checkout", ~w(git remote set-url origin) ++ [url], src, deadline, git_env),
           :ok <- run_ok("checkout", ~w(git fetch --depth 1 origin main), src, deadline, git_env),
           :ok <- run_ok("checkout", ~w(git reset --hard FETCH_HEAD), src, deadline, git_env) do
        run_ok("checkout", clean, src, deadline, git_env)
      end
    else
      parent = Path.dirname(src)
      File.mkdir_p!(parent)
      args = ~w(git clone --depth 1 --branch main) ++ [url, src]
      run_ok("checkout", args, parent, deadline, git_env)
    end
  end

  defp run_ok(name, argv, cd, deadline, extra_env) do
    with {:ok, _} <- step(name, argv, cd, deadline, extra_env), do: :ok
  end

  ## Steps

  defp step(name, argv, cd, deadline, extra_env \\ %{}) do
    env = Config.get(:build_env) |> Map.merge(%{"MIX_ENV" => "dev"}) |> Map.merge(extra_env)
    timeout = deadline - System.monotonic_time(:millisecond)
    work = Path.join(Config.get(:work_dir), "home")

    case Command.run(argv, cd: cd, env: env, timeout: max(timeout, 0), writable: [work]) do
      {:ok, out} ->
        {:ok, out}

      {:error, {:exit, status, out}} ->
        {:error, %{step: name, output: out <> "\n(exit status #{status})"}}

      {:error, {:timeout, out}} ->
        {:error, %{step: name, output: out <> "\n(build stopped: over its time limit)"}}
    end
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
