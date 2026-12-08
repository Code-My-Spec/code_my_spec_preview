defmodule PhoenixBrowser.Handler do
  @moduledoc """
  Answers the page's HTTP requests with the app's endpoint.

  The Service Worker hands each request to the page, which calls this server
  through `Popcorn.Proxy` (`popcorn.call("phoenix_browser", request)`). Each
  request runs in its own process, so a long poll doesn't hold up the rest.
  A WebSocket handshake (`"websocket"` set) that the endpoint upgrades keeps
  its process as the connection (`PhoenixBrowser.WebSocket`).

  Requests are maps with string keys: `method`, `url` (absolute), `headers`
  (`[[name, value]]`) and `body` (binary). Replies are
  `%{"status", "headers", "body"}`, the body base64-encoded: Popcorn sends
  a reply to JavaScript as JSON, and base64 has nothing to escape, where a
  page has thousands of `"`. (Escaping big strings made the heap grow and
  shrink, which leaked Wasm memory; see the `-Mursbcst` flag in `__host.js`.)

  Cookies live here: a Service Worker can neither read a request's cookies
  nor set a response's, so this server keeps the jar, adds it to requests and
  applies `set-cookie` from responses.

  The endpoint's `url` becomes the page's origin on the first request, so
  links the app builds with `url/1` (emails, redirects) point at the preview.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: :phoenix_browser)

  @impl true
  def init(nil), do: {:ok, %{cookies: %{}, origin: nil}}

  @impl true
  # A new build of the app, from the page (see PhoenixBrowser.HotReload).
  # Here, so two reloads never overlap and no request starts mid-swap.
  def handle_call(%{"hot_reload" => tar}, _from, state) do
    {:reply, PhoenixBrowser.HotReload.apply(Base.decode64!(tar)), state}
  end

  def handle_call(%{"url" => url} = request, from, state) do
    endpoint = PhoenixBrowser.endpoint()
    state = put_origin(endpoint, url, state)
    cookies = state.cookies
    server = self()

    Task.start(fn ->
      PhoenixBrowser.Migrator.ready()
      PhoenixBrowser.Sync.Carrier.start()
      result = answer(endpoint, request, cookies)
      # Anything but a read may have written: its changes go out now.
      if request["method"] not in ["GET", "HEAD"], do: PhoenixBrowser.Sync.Carrier.wrote()

      case {result, request["websocket"]} do
        {{:upgrade, upgrade}, id} when is_binary(id) ->
          PhoenixBrowser.WebSocket.run(upgrade, id, from)

        {{:upgrade, _}, _} ->
          GenServer.reply(from, %{"status" => 400, "headers" => [], "body" => ""})

        {reply, _} ->
          send(server, {:set_cookies, reply["headers"]})
          GenServer.reply(from, reply)
      end
    end)

    {:noreply, state}
  end

  # What the sync has recorded, for the page and for tests. Not the app's route, and not under /__, which the static host answers.
  defp answer(endpoint, %{"url" => url} = request, cookies) do
    case URI.parse(url).path do
      "/_sync/status" ->
        body = JSON.encode!(PhoenixBrowser.Sync.status())
        %{"status" => 200, "headers" => [["content-type", "application/json"]], "body" => Base.encode64(body)}

      _ ->
        PhoenixBrowser.Conn.run(endpoint, request, cookies)
    end
  end

  @impl true
  def handle_info({:set_cookies, headers}, state) do
    cookies =
      for ["set-cookie", value] <- headers, reduce: state.cookies do
        jar -> apply_set_cookie(jar, value)
      end

    {:noreply, %{state | cookies: cookies}}
  end

  defp put_origin(endpoint, url, state) do
    uri = URI.parse(url)
    origin = {uri.scheme, uri.host, uri.port}

    if origin != state.origin do
      app = PhoenixBrowser.otp_app()
      config = Application.get_env(app, endpoint, [])
      config = Keyword.put(config, :url, scheme: uri.scheme, host: uri.host, port: uri.port)
      Application.put_env(app, endpoint, config)
      endpoint.config_change([{endpoint, config}], [])
    end

    %{state | origin: origin}
  end

  defp apply_set_cookie(jar, header) do
    [pair | attrs] = String.split(header, ";")

    case String.split(String.trim(pair), "=", parts: 2) do
      [name, value] ->
        expired? =
          Enum.any?(attrs, fn attr ->
            attr = attr |> String.trim() |> String.downcase()
            attr == "max-age=0" or String.starts_with?(attr, "expires=thu, 01 jan 1970")
          end)

        if expired?, do: Map.delete(jar, name), else: Map.put(jar, name, value)

      _ ->
        jar
    end
  end
end
