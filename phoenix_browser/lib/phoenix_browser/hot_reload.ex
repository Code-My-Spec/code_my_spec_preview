defmodule PhoenixBrowser.HotReload do
  @moduledoc """
  Swaps a new build of the app into the running BEAM, so an open preview
  shows it without a reload: the database, the session and every LiveView's
  state stay.

  The page sends the new build's app bundle (Popcorn's `app` tar: the
  project's `lib/<app>/ebin` and `lib/<app>/priv`); the preview server only
  offers it when nothing outside that bundle changed. Here:

    * each file is written over the one the BEAM booted from, so a module
      loaded later, a migration or a static asset reads the new one;
    * each module whose code changed and is loaded is purged and loaded
      again (a process still running the old code is killed by the purge,
      as with any hot code load);
    * the endpoint is told its config changed, so it reads the new static
      manifest (new CSS digests);
    * every LiveView re-renders with the new code (LiveView's own
      `:phoenix_live_reload` handling), keeping its assigns.

  Returns `%{"ok" => true, "modules" => [...], "live_views" => n}` or
  `%{"ok" => false, "error" => message}`; the page reloads on an error.
  """
  require Logger

  def apply(tar) do
    {:ok, entries} = :erl_tar.extract({:binary, tar}, [:memory])

    files =
      for {name, content} <- entries, path = target(List.to_string(name)), do: {path, content}

    changed =
      for {path, content} <- files, reduce: [] do
        changed ->
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, content)
          if Path.extname(path) == ".beam", do: load(path, content, changed), else: changed
      end

    endpoint = PhoenixBrowser.endpoint()
    endpoint.config_change([], [])
    # New migrations run before anything renders with code that needs them.
    PhoenixBrowser.Migrator.pending()
    PhoenixBrowser.Migrator.ready()
    live_views = rerender()

    Logger.info("hot reload: #{length(changed)} modules, #{live_views} live views")

    %{
      "ok" => true,
      "modules" => Enum.map(changed, &inspect/1),
      "live_views" => live_views,
      "static" => assets(endpoint, files)
    }
  rescue
    error ->
      Logger.error("hot reload failed: " <> Exception.format(:error, error, __STACKTRACE__))
      %{"ok" => false, "error" => Exception.message(error)}
  end

  # "lib/<app>/<rest>" in the tar, where the BEAM has that app. Anything
  # else (an app it doesn't have) is skipped: the server sends a full reload
  # for those.
  defp target(name) do
    with ["lib", app | rest] when rest != [] <- Path.split(name),
         {:ok, dir} <- lib_dir(app) do
      Path.join([dir | rest])
    else
      _ -> nil
    end
  end

  defp lib_dir(app) do
    case :code.lib_dir(String.to_existing_atom(app)) do
      {:error, _} -> :error
      dir -> {:ok, List.to_string(dir)}
    end
  rescue
    ArgumentError -> :error
  end

  # A loaded module whose code differs is loaded again; one that isn't
  # loaded yet will load the new file when first called.
  defp load(path, beam, changed) do
    module = path |> Path.basename(".beam") |> String.to_atom()

    if :code.is_loaded(module) != false and module.module_info(:md5) != md5(beam) do
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, String.to_charlist(path), beam)
      [module | changed]
    else
      changed
    end
  end

  defp md5(beam) do
    {:ok, {_, md5}} = :beam_lib.md5(beam)
    md5
  end

  # Each stylesheet and script in the new static manifest, by its undigested
  # path, with the path the endpoint now gives it: the page swaps in the
  # stylesheets, and reloads if a script changed.
  defp assets(endpoint, files) do
    with {_, json} <-
           Enum.find(files, fn {path, _} ->
             String.ends_with?(path, "priv/static/cache_manifest.json")
           end),
         {:ok, %{"latest" => latest}} <- Phoenix.json_library().decode(json) do
      for {logical, _} <- latest, Path.extname(logical) in [".css", ".js"], into: %{} do
        {"/" <> logical, endpoint.static_path("/" <> logical)}
      end
    else
      _ -> %{}
    end
  end

  defp rerender do
    pids = for pid <- Process.list(), live_view?(pid), do: pid
    for pid <- pids, do: send(pid, {:phoenix_live_reload, "live_view", nil})
    length(pids)
  end

  # A LiveView's process gives its view as its initial call, `{view, :mount, 3}`.
  defp live_view?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> match?({_, :mount, 3}, dict[:"$initial_call"])
      nil -> false
    end
  end
end
