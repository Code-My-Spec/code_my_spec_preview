defmodule CodeMySpecPreview.Builds do
  @moduledoc """
  Builds apps on request, one build at a time per app.

  `build/2` blocks until a build that includes the request finishes. A
  request that arrives while the app is building waits for the next build;
  requests that pile up meanwhile share that one build, using the newest
  source, so a burst of pushes costs two builds, not one per push.

  A successful build is broadcast on `topic(slug)` as `{:built, release}`.
  """

  alias CodeMySpecPreview.Builds.AppServer

  @registry CodeMySpecPreview.Builds.Registry
  @supervisor CodeMySpecPreview.Builds.Supervisor

  @slug ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

  def child_specs do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]
  end

  @doc false
  def registry, do: @registry

  @doc "A slug is one DNS label: lowercase letters, digits and inner hyphens."
  def valid_slug?(slug), do: is_binary(slug) and Regex.match?(@slug, slug)

  def topic(slug), do: "preview:" <> slug

  @doc """
  Returns `{:ok, %{preview_url, build_ms, warnings, release}}` or
  `{:error, %{step, output}}`. See `CodeMySpecPreview.Builder` for sources.
  """
  def build(slug, source) do
    true = valid_slug?(slug)
    GenServer.call(server(slug), {:build, source}, :infinity)
  catch
    # The app was deleted before its server took this request: build afresh.
    :exit, {:normal, _} -> build(slug, source)
  end

  @doc """
  Stops `slug`'s builds (its callers get `{:error, %{step: "deleted"}}`) and
  removes its checkout, caches and releases. Deleting an unknown app is fine.

  The app's own server does it, so no build of the app can start meanwhile.
  """
  def delete(slug) do
    true = valid_slug?(slug)
    GenServer.call(server(slug), :delete, :infinity)
  catch
    :exit, {:normal, _} -> delete(slug)
  end

  @doc false
  def remove!(slug) do
    File.rm_rf!(Path.join([CodeMySpecPreview.Config.get(:work_dir), "apps", slug]))
    CodeMySpecPreview.Store.delete!(slug)
  end

  defp server(slug) do
    case DynamicSupervisor.start_child(@supervisor, {AppServer, slug}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @doc false
  def via(slug), do: {:via, Registry, {@registry, slug}}
end
