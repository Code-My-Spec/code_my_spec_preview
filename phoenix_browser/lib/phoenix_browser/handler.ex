defmodule PhoenixBrowser.Handler do
  @moduledoc """
  Answers the page's HTTP requests with the app's endpoint.

  The Service Worker hands each request to the page, which calls this server
  through `Popcorn.Proxy` (`popcorn.call("phoenix_browser", request)`). Each
  request runs in its own process, so a long poll doesn't hold up the rest.

  Requests are maps with string keys: `method`, `url` (absolute), `headers`
  (`[[name, value]]`) and `body` (binary). Replies are
  `%{"status", "headers", "body"}`.

  Cookies live here: a Service Worker can neither read a request's cookies
  nor set a response's, so this server keeps the jar, adds it to requests and
  applies `set-cookie` from responses.
  """
  use GenServer


  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: :phoenix_browser)

  @impl true
  def init(nil), do: {:ok, %{cookies: %{}}}

  @impl true
  def handle_call(%{"url" => _} = request, from, state) do
    endpoint = PhoenixBrowser.endpoint()
    cookies = state.cookies
    server = self()

    Task.start(fn ->
      PhoenixBrowser.Migrator.ready()
      reply = PhoenixBrowser.Conn.run(endpoint, request, cookies)
      send(server, {:set_cookies, reply["headers"]})
      GenServer.reply(from, reply)
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:set_cookies, headers}, state) do
    cookies =
      for ["set-cookie", value] <- headers, reduce: state.cookies do
        jar -> apply_set_cookie(jar, value)
      end

    {:noreply, %{state | cookies: cookies}}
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
