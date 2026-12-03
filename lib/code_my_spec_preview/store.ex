defmodule CodeMySpecPreview.Store do
  @moduledoc """
  Built files, kept once by content hash, and each app's releases.

      <store_dir>/objects/<ab>/<sha256>       one file, shared by every app
      <store_dir>/apps/<slug>/releases/<id>.json   only the current one
      <store_dir>/apps/<slug>/current         the id being served

  A release is `%{"id", "files" => %{url_path => hash}, "routes", "built_at"}`.
  Stdlib, deps and PGlite are the same bytes from build to build and app to
  app, so a build only adds the files that changed.

  Publishing swaps `current` with a rename, so a reader sees the old release
  or the new one, never part of either. The current release of each app is
  cached in ETS, owned by this process. Files that no current release uses
  stay until `collect_garbage!/0`.
  """
  use GenServer

  alias CodeMySpecPreview.Config

  @table __MODULE__

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Stores the file at `path` (if its content isn't already stored) and returns its hash."
  def put_file!(path) do
    hash = hash_file(path)
    dest = object_path(hash)

    unless File.exists?(dest) do
      File.mkdir_p!(Path.dirname(dest))
      tmp = dest <> ".tmp-#{System.unique_integer([:positive])}"
      File.cp!(path, tmp)
      File.rename!(tmp, dest)
    end

    hash
  end

  @doc """
  Stores `path` as the `encoding` (`"br"`) copy of the object `hash`, at
  `object_path(hash) <> "." <> encoding`, if there isn't one.
  """
  def put_encoded!(hash, encoding, path) do
    dest = object_path(hash) <> "." <> encoding

    unless File.exists?(dest) do
      tmp = dest <> ".tmp-#{System.unique_integer([:positive])}"
      File.cp!(path, tmp)
      File.rename!(tmp, dest)
    end

    :ok
  end

  @doc "Where the file with this hash is."
  def object_path(hash) do
    <<prefix::binary-size(2), _::binary>> = hash
    Path.join([Config.get(:store_dir), "objects", prefix, hash])
  end

  @doc "Writes a release and makes it the one served for `slug`."
  def publish!(slug, files, routes) do
    id = "#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"

    release = %{
      "id" => id,
      "files" => files,
      "routes" => routes,
      "built_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    dir = app_dir(slug)
    File.mkdir_p!(Path.join(dir, "releases"))
    File.write!(Path.join([dir, "releases", id <> ".json"]), JSON.encode!(release))

    tmp = Path.join(dir, "current.tmp")
    File.write!(tmp, id)
    File.rename!(tmp, Path.join(dir, "current"))

    :ets.insert(@table, {slug, release})
    prune_releases(dir, id)
    release
  end

  @doc "The slugs of the apps with releases."
  def apps do
    case File.ls(Path.join(Config.get(:store_dir), "apps")) do
      {:ok, slugs} -> slugs
      {:error, _} -> []
    end
  end

  @doc "When `slug`'s current release was published, in Unix seconds, or nil."
  def built_at(slug) do
    case File.stat(Path.join(app_dir(slug), "current"), time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _} -> nil
    end
  end

  @doc """
  Removes every app's old releases, and every stored file that no current
  release uses. Returns `{files, bytes}` removed.

  A release uses the files it lists and the shared runtime files its
  scripts and manifests refer to by hash (`CodeMySpecPreview.Shared`).
  Call it only while nothing builds: a build stores its files before it
  publishes the release that uses them.
  """
  def collect_garbage! do
    used =
      for slug <- apps(), release = load_current(slug), reduce: MapSet.new() do
        used ->
          prune_releases(app_dir(slug), release["id"])

          Enum.reduce(release["files"], used, fn {path, hash}, used ->
            used = MapSet.put(used, hash)

            if Path.extname(path) in ~w(.js .mjs .json .html),
              do: MapSet.union(used, hashes_in(object_path(hash))),
              else: used
          end)
      end

    for path <- Path.wildcard(Path.join([Config.get(:store_dir), "objects", "*", "*"])),
        hash = path |> Path.basename() |> String.split(".") |> hd(),
        not MapSet.member?(used, hash),
        {:ok, %{size: size}} <- [File.stat(path)],
        :ok <- [File.rm(path)],
        reduce: {0, 0} do
      {files, bytes} -> {files + 1, bytes + size}
    end
  end

  defp hashes_in(path) do
    case File.read(path) do
      {:ok, text} -> ~r/[0-9a-f]{64}/ |> Regex.scan(text) |> List.flatten() |> MapSet.new()
      {:error, _} -> MapSet.new()
    end
  end

  defp prune_releases(dir, keep) do
    for name <- File.ls!(Path.join(dir, "releases")), name != keep <> ".json" do
      File.rm(Path.join([dir, "releases", name]))
    end
  end

  @doc "The release being served for `slug`, or nil before its first successful build."
  def current(slug) do
    case :ets.lookup(@table, slug) do
      [{^slug, release}] -> release
      [] -> load_current(slug)
    end
  end

  @doc """
  Forgets `slug`'s releases. Its objects stay: other apps may share them.
  """
  def delete!(slug) do
    File.rm_rf!(app_dir(slug))
    :ets.delete(@table, slug)
    :ok
  end

  defp load_current(slug) do
    dir = app_dir(slug)

    with {:ok, id} <- File.read(Path.join(dir, "current")),
         {:ok, json} <- File.read(Path.join([dir, "releases", id <> ".json"])) do
      release = JSON.decode!(json)
      :ets.insert(@table, {slug, release})
      release
    else
      _ -> nil
    end
  end

  defp app_dir(slug), do: Path.join([Config.get(:store_dir), "apps", slug])

  defp hash_file(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
