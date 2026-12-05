defmodule CodeMySpecPreviewWeb.PreviewPlug do
  @moduledoc """
  Serves previews: every request whose host is `<slug>.<domain>` is answered
  here, from that app's current release, and never reaches this server's
  own static files or router.

    * A file in the release is sent as is, pre-compressed when the release
      has a `.br` or `.gz` of it and the browser accepts that.
    * Any other path gets the release's `index.html`: the host page that
      boots the whole app in the browser (see `phoenix_browser`), which then
      answers that path itself.
    * `/__preview/events` streams `built` events, and `/__preview/preview.js`
      (added to the host page) swaps the new build into the running app on
      one, or reloads the page, and shows the badge.

  Every response is cross-origin isolated (COOP/COEP), which Popcorn needs,
  and embeddable from another origin (CORP), which the preview pane needs.

  On any host, `/__shared/<sha256>/<name>` is a stored file every preview
  fetches from the same URL (see `CodeMySpecPreview.Shared`): immutable, and
  readable cross-origin.
  """
  @behaviour Plug

  import Plug.Conn

  alias CodeMySpecPreview.{Builds, Config, Store}

  @heartbeat_ms 25_000

  # Popcorn's bundle of the project's own apps (ebin and priv).
  @app_bundle ~r{\A/__popcorn/otp/lib/app\.[0-9a-f]+\.tar\z}
  # What else a build that only changed the app bundle changes: Popcorn's
  # list of bundles, which names it.
  @hot_ok ["/__popcorn/otp/manifest.json"]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{path_info: ["__shared", hash, name]} = conn, _opts) do
    if Config.get(:shared_url) && hash =~ ~r/\A[0-9a-f]{64}\z/,
      do: conn |> shared(hash, name) |> halt(),
      else: conn
  end

  def call(conn, _opts) do
    case slug(conn.host) do
      nil -> conn
      slug -> conn |> isolate() |> serve(slug) |> halt()
    end
  end

  @doc "The app slug for a preview host, or nil for any other host."
  def slug(host) do
    suffix = "." <> Config.get(:domain)

    with true <- String.ends_with?(host, suffix),
         slug = String.replace_suffix(host, suffix, ""),
         true <- Builds.valid_slug?(slug) do
      slug
    else
      _ -> nil
    end
  end

  defp isolate(conn) do
    conn
    |> put_resp_header("cross-origin-opener-policy", "same-origin")
    |> put_resp_header("cross-origin-embedder-policy", "require-corp")
    |> put_resp_header("cross-origin-resource-policy", "cross-origin")
    |> put_resp_header("x-content-type-options", "nosniff")
  end

  defp serve(%{method: method} = conn, _slug) when method not in ["GET", "HEAD"],
    do: send_resp(conn, 405, "")

  defp serve(%{request_path: "/__preview/preview.js"} = conn, _slug) do
    conn
    |> put_resp_content_type("text/javascript")
    |> put_resp_header("cache-control", "no-cache")
    |> send_file(200, Application.app_dir(:code_my_spec_preview, "priv/preview/preview.js"))
  end

  defp serve(%{request_path: "/__preview/events"} = conn, slug), do: events(conn, slug)

  defp serve(conn, slug) do
    case Store.current(slug) do
      nil -> page(conn, 404, "No build yet", "This app hasn't built successfully yet.")
      release -> serve_release(conn, release)
    end
  end

  defp serve_release(conn, release) do
    path = normalize(conn.request_path)

    cond do
      hash = release["files"][path] ->
        send_object(conn, release, path, hash)

      hash = release["files"]["/index.html"] ->
        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-cache")
        |> send_resp(200, host_page(File.read!(Store.object_path(hash)), release["id"]))

      true ->
        page(conn, 404, "Not found", "This build has no page to open.")
    end
  end

  defp normalize("/"), do: "/"
  defp normalize(path), do: String.trim_trailing(path, "/")

  ## Files

  defp send_object(conn, release, path, hash) do
    {hash, encoding} = encoded(conn, release, path, hash)
    etag = ~s("#{hash}")

    conn =
      conn
      |> put_resp_content_type(MIME.from_path(path), nil)
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("etag", etag)
      |> put_resp_header("vary", "accept-encoding")

    conn = if encoding, do: put_resp_header(conn, "content-encoding", encoding), else: conn

    if etag in get_req_header(conn, "if-none-match"),
      do: send_resp(conn, 304, ""),
      else: send_file(conn, 200, Store.object_path(hash))
  end

  defp encoded(conn, release, path, hash) do
    accept = conn |> get_req_header("accept-encoding") |> Enum.join(",")

    cond do
      accept =~ "br" and release["files"][path <> ".br"] ->
        {release["files"][path <> ".br"], "br"}

      accept =~ "gzip" and release["files"][path <> ".gz"] ->
        {release["files"][path <> ".gz"], "gzip"}

      true ->
        {hash, nil}
    end
  end

  defp shared(%{method: method} = conn, _hash, _name) when method not in ["GET", "HEAD"],
    do: send_resp(conn, 405, "")

  defp shared(conn, hash, name) do
    path = Store.object_path(hash)
    br = path <> ".br"
    accept = conn |> get_req_header("accept-encoding") |> Enum.join(",")

    conn =
      conn
      |> put_resp_content_type(MIME.from_path(name), nil)
      |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
      |> put_resp_header("access-control-allow-origin", "*")
      |> put_resp_header("cross-origin-resource-policy", "cross-origin")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("vary", "accept-encoding")

    cond do
      accept =~ "br" and File.exists?(br) ->
        conn |> put_resp_header("content-encoding", "br") |> send_file(200, br)

      File.exists?(path) ->
        send_file(conn, 200, path)

      true ->
        conn |> put_resp_header("cache-control", "no-store") |> send_resp(404, "")
    end
  end

  ## Reload events

  defp events(conn, slug) do
    Phoenix.PubSub.subscribe(CodeMySpecPreview.PubSub, Builds.topic(slug))
    current = Store.current(slug)

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    # The release this connection started on: a page that missed a build
    # while disconnected compares it with its own and reloads.
    case chunk(conn, "event: hello\ndata: #{current && current["id"]}\n\n") do
      {:ok, conn} -> stream_events(conn, current)
      {:error, _} -> conn
    end
  end

  # `shown` is the release the page has: a build that changed only the
  # app's own bundle goes out with that bundle's path, for preview.js to
  # swap in without a reload (see PhoenixBrowser.HotReload).
  defp stream_events(conn, shown) do
    {message, shown} =
      receive do
        {:built, release} ->
          data = %{
            "id" => release["id"],
            "app" => shown && hot_swap(shown["files"], release["files"])
          }

          {"event: built\ndata: #{Jason.encode!(data)}\n\n", release}
      after
        @heartbeat_ms -> {": ping\n\n", shown}
      end

    case chunk(conn, message) do
      {:ok, conn} -> stream_events(conn, shown)
      {:error, _} -> conn
    end
  end

  @doc """
  The new app bundle's path if it is all that changed from `old` to `new`
  (release files, `url_path => hash`), else nil. Compressed copies count as
  their file.
  """
  def hot_swap(old, new) do
    changed =
      for path <- Map.keys(old) ++ Map.keys(new),
          old[path] != new[path],
          uniq: true,
          do: String.replace(path, ~r/\.(br|gz)\z/, "")

    {apps, others} = Enum.split_with(changed, &(&1 =~ @app_bundle))
    if others -- @hot_ok == [], do: Enum.find(apps, &Map.has_key?(new, &1))
  end

  ## Pages

  # The release id lets preview.js tell a page that missed a build.
  defp host_page(html, release_id) do
    tags =
      ~s(<meta name="preview-release" content="#{esc(release_id)}" />) <>
        ~s(<script defer src="/__preview/preview.js"></script>)

    if html =~ "</head>",
      do: String.replace(html, "</head>", tags <> "</head>", global: false),
      else: tags <> html
  end

  defp page(conn, status, title, body) do
    html = """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>#{esc(title)}</title>
        <style>
          body { font: 16px/1.5 system-ui, sans-serif; margin: 0; min-height: 100vh; display: grid; place-items: center; background: #fafafa; color: #18181b; }
          main { max-width: 32rem; padding: 2rem; }
          h1 { font-size: 1.5rem; margin: 0 0 .5rem; }
          p { color: #52525b; }
          a { color: #18181b; }
          @media (prefers-color-scheme: dark) { body { background: #09090b; color: #fafafa; } p { color: #a1a1aa; } a { color: #fafafa; } }
        </style>
        <script defer src="/__preview/preview.js"></script>
      </head>
      <body>
        <main><h1>#{esc(title)}</h1><p>#{esc(body)}</p></main>
      </body>
    </html>
    """

    conn |> put_resp_content_type("text/html") |> send_resp(status, html)
  end

  defp esc(nil), do: ""
  defp esc(s), do: s |> Plug.HTML.html_escape_to_iodata() |> IO.iodata_to_binary()
end
