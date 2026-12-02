defmodule CodeMySpecPreview.Shared do
  @moduledoc """
  The big runtime files (the BEAM's and PGlite's wasm, PGlite's data, the
  OTP and deps bundles) served at one URL for every app, so a browser
  downloads each once, not once per app.

  Each preview is its own origin, and the browser caches by URL. Built
  output refers to these files relative to itself, which makes a different
  URL per app; `rewrite!/1` points those references at
  `<shared_url><sha256>/<name>`, served from the store by
  `CodeMySpecPreviewWeb.PreviewPlug` as immutable and CORS-enabled. The
  page's workers stay on its own origin: only files fetched from them move.

  Off when `:shared_url` is nil.
  """

  alias CodeMySpecPreview.{Config, Store}

  @exts ~w(.wasm .data .tar)

  # `new URL("beam.wasm", import.meta.url)`, as Emscripten and esbuild
  # write it.
  @relative_url ~r/new URL\("(?:\.\/)?([^"\/]+)",\s*import\.meta\.url\)/

  @doc "Rewrites the built output in `dist` in place. Returns `:ok`."
  def rewrite!(dist) do
    case Config.get(:shared_url) do
      nil -> :ok
      base -> rewrite!(dist, base)
    end
  end

  defp rewrite!(dist, base) do
    files = Path.wildcard(Path.join(dist, "**"), match_dot: true) |> Enum.filter(&File.regular?/1)

    shared =
      for path <- files, Path.extname(path) in @exts, into: %{} do
        hash = Store.put_file!(path)
        br = path <> ".br"
        if File.exists?(br), do: Store.put_encoded!(hash, "br", br)
        {path, base <> hash <> "/" <> Path.basename(path)}
      end

    for path <- files, Path.extname(path) in ~w(.js .mjs) do
      update(path, fn js ->
        Regex.replace(@relative_url, js, fn whole, name ->
          case shared[Path.join(Path.dirname(path), name)] do
            nil -> whole
            url -> ~s[new URL("#{url}")]
          end
        end)
      end)
    end

    for path <- files, Path.basename(path) == "manifest.json" do
      update(path, &rewrite_manifest(&1, Path.dirname(path), shared))
    end

    :ok
  end

  # Popcorn's manifest: each bundle's `tar`, relative to the manifest.
  defp rewrite_manifest(json, dir, shared) do
    case Jason.decode(json) do
      {:ok, %{"bundles" => bundles} = manifest} when is_map(bundles) ->
        bundles =
          Map.new(bundles, fn
            {name, %{"tar" => tar} = entry} when is_binary(tar) ->
              {name, Map.put(entry, "tar", shared[Path.expand(tar, dir)] || tar)}

            other ->
              other
          end)

        Jason.encode!(%{manifest | "bundles" => bundles})

      _ ->
        json
    end
  end

  # A changed file's compressed copies would serve the old bytes: the .br
  # goes (there is no brotli here) and the .gz is made again.
  defp update(path, fun) do
    old = File.read!(path)
    new = fun.(old)

    if new != old do
      File.write!(path, new)
      File.rm(path <> ".br")
      File.write!(path <> ".gz", :zlib.gzip(new))
    end
  end
end
