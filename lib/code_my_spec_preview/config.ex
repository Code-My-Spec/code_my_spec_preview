defmodule CodeMySpecPreview.Config do
  @moduledoc """
  The preview settings, from `config :code_my_spec_preview, :previews`.

    * `:domain`: previews are served at `<slug>.<domain>`.
    * `:public_url`: the preview URL, with `{slug}` in it.
    * `:work_dir`: per-app checkouts and build caches. No spaces: the brotli
      NIF doesn't build in a path with one.
    * `:store_dir`: built files by content hash, and each app's releases.
    * `:timeout_ms`: a build's deadline. `:cold_timeout_ms` is the deadline
      for an app's first build, which compiles every dep.
    * `:max_output_bytes`: the most a build's files may add up to as sent,
      counting the brotli copy where there is one.
    * `:sandbox`: see `CodeMySpecPreview.Sandbox`.
    * `:build_env`: the whole environment a build runs with, besides its
      `HOME` (`CodeMySpecPreview.Builder.home/1`).
    * `:allow_path_sources`: whether a build may copy a local directory
      instead of cloning. Development and tests only.
    * `:phoenix_browser`: the phoenix_browser checkout each build adds to
      the app as a path dep (read-only in the sandbox).
    * `:generator`: how `POST /generate` makes a new app. `:command` is the
      argv before the path and flags (`mix cms.new`), `:ash_command` the
      same for a request whose stack is Ash (`mix cms_ash.new`); `:archives`,
      when set, is the Mix archives dir that holds `cms_new` and
      `cms_ash_new` (`MIX_ARCHIVES`, mounted
      read-only into the sandbox), else the build's `HOME/.mix/archives`.
      `:lock` is the argv that writes the new app's `mix.lock` before its
      first push (default `mix deps.get`).
    * `:shared_url`: where every preview fetches the big runtime files
      (see `CodeMySpecPreview.Shared`), or nil to serve them per app.
    * `:seed`: whether an app's first build starts from the template's
      compiled deps (see `CodeMySpecPreview.Builder.build_seed/0`). Needs
      the bwrap sandbox.
    * `:max_builds`, `:build_memory_mb`, `:max_disk_percent`: how many
      builds may run at once, the free memory another one needs to start,
      and how full the disk may get before the apps built longest ago are
      deleted (nil: never). See `CodeMySpecPreview.Capacity`.
    * `:sync_url` (optional): the sync platform. With it, each app's data
      syncs between a person's devices through that platform, where the app
      is registered under its slug with the preview's origin. Without it the
      data stays in each browser.
    * `:sync_urls` (optional): the platforms a build request may ask for by
      name (`"sync_url"`), for one builder serving several environments.
      Default: `:sync_url` alone.
  """

  def get(key),
    do: Application.fetch_env!(:code_my_spec_preview, :previews) |> Keyword.fetch!(key)

  def sync_url,
    do: Application.fetch_env!(:code_my_spec_preview, :previews) |> Keyword.get(:sync_url)

  @doc "The sync platforms a build request may name with `sync_url`."
  def sync_urls do
    previews = Application.fetch_env!(:code_my_spec_preview, :previews)
    Keyword.get(previews, :sync_urls) || List.wrap(Keyword.get(previews, :sync_url))
  end

  def preview_url(slug), do: String.replace(get(:public_url), "{slug}", slug)
end
