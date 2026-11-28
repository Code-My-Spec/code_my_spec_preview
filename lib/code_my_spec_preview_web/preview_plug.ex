defmodule CodeMySpecPreviewWeb.PreviewPlug do
  @moduledoc """
  Serves previews: every request whose host is `<slug>.<domain>` is answered
  here, from that app's current release, and never reaches this server's
  own static files or router.

    * A file in the release is sent as is, pre-compressed when the release
      has a `.br` or `.gz` of it and the browser accepts that.
    * A path that matches a `live_local` route from the manifest gets the
      page shell, which mounts that view in the browser.
    * `/`, when the app serves its home from the server (a new app does),
      redirects to its first browser page, so a preview link opens on one.
    * Anything else needs the app's server: a "host your app" page.
    * `/__preview/events` streams `built` events, and `/__preview/preview.js`
      (in every shell) reloads the page on one and shows the badge.

  Every response is cross-origin isolated (COOP/COEP), which Popcorn needs,
  and embeddable from another origin (CORP), which the preview pane needs.
  """
  @behaviour Plug

  import Plug.Conn

  alias CodeMySpecPreview.{Builds, Config, Store}

  @heartbeat_ms 25_000

  @impl true
  def init(opts), do: opts

  @impl true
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
      nil -> page(conn, 404, "No build yet", "This app hasn't built successfully yet.", [])
      release -> serve_release(conn, release)
    end
  end

  defp serve_release(conn, release) do
    path = normalize(conn.request_path)

    cond do
      hash = release["files"][path] ->
        send_object(conn, release, path, hash)

      route = Enum.find(release["routes"], &route_match?(&1["path"], path)) ->
        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-cache")
        |> send_resp(200, shell(route["view"], release["id"]))

      first = path == "/" && first_page(release["routes"]) ->
        conn
        |> put_resp_header("location", first)
        |> put_resp_header("cache-control", "no-cache")
        |> send_resp(302, "")

      true ->
        page(
          conn,
          404,
          "This page needs a server",
          "Previews run in your browser, so they can only show the app's local pages. Host your app to serve the rest.",
          release["routes"]
        )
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

  ## Routes

  defp first_page(routes) do
    Enum.find_value(routes, fn %{"path" => p} ->
      if not String.contains?(p, [":", "*"]), do: p
    end)
  end

  @doc "Whether a request path matches a Phoenix route path (with `:param` and `*glob`)."
  def route_match?(route, path), do: segments_match?(split(route), split(path))

  defp split(path), do: String.split(path, "/", trim: true)

  defp segments_match?([], []), do: true
  defp segments_match?(["*" <> _], _rest), do: true
  defp segments_match?([":" <> _ | route], [_ | path]), do: segments_match?(route, path)
  defp segments_match?([seg | route], [seg | path]), do: segments_match?(route, path)
  defp segments_match?(_, _), do: false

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
      {:ok, conn} -> stream_events(conn)
      {:error, _} -> conn
    end
  end

  defp stream_events(conn) do
    message =
      receive do
        {:built, release} -> "event: built\ndata: #{release["id"]}\n\n"
      after
        @heartbeat_ms -> ": ping\n\n"
      end

    case chunk(conn, message) do
      {:ok, conn} -> stream_events(conn)
      {:error, _} -> conn
    end
  end

  ## Pages

  defp shell(view, release_id) do
    """
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content="preview" />
        <meta name="preview-release" content="#{esc(release_id)}" />
        <title>Preview</title>
        <link rel="stylesheet" href="/assets/css/app.css" />
        <script defer type="module" src="/assets/js/app.js"></script>
        <script defer src="/__preview/preview.js"></script>
      </head>
      <body>
        <div id="main-llv-hook" data-pop-view="#{esc(view)}" data-pop-id="main" data-pop-main>
          <div id="main-llv-root" data-pop-root data-pop-ssr="false"></div>
        </div>
      </body>
    </html>
    """
  end

  defp page(conn, status, title, body, routes) do
    links =
      for %{"path" => p} <- routes, not String.contains?(p, [":", "*"]) do
        ~s(<li><a href="#{esc(p)}">#{esc(p)}</a></li>)
      end

    list = if links == [], do: "", else: "<p>Pages you can open here:</p><ul>#{links}</ul>"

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
        <main><h1>#{esc(title)}</h1><p>#{esc(body)}</p>#{list}</main>
      </body>
    </html>
    """

    conn |> put_resp_content_type("text/html") |> send_resp(status, html)
  end

  defp esc(nil), do: ""
  defp esc(s), do: s |> Plug.HTML.html_escape_to_iodata() |> IO.iodata_to_binary()
end
