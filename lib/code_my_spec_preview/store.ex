defmodule CodeMySpecPreview.Store do
  @moduledoc """
  Built files, kept once by content hash, and each app's releases.

      <store_dir>/objects/<ab>/<sha256>       one file, shared by every app
      <store_dir>/apps/<slug>/releases/<id>.json
      <store_dir>/apps/<slug>/current         the id being served

  A release is `%{"id", "files" => %{url_path => hash}, "routes", "built_at"}`.
  Stdlib, deps and PGlite are the same bytes from build to build and app to
  app, so a build only adds the files that changed.

  Publishing swaps `current` with a rename, so a reader sees the old release
  or the new one, never part of either. The current release of each app is
  cached in ETS, owned by this process.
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
    release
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
