defmodule PhoenixBrowser.Conn do
  @moduledoc """
  Runs one request through an endpoint, as a `Plug.Conn.Adapter`: the
  request comes from the page, and the response goes back to it whole
  (chunked responses are collected until the endpoint returns).
  """
  @behaviour Plug.Conn.Adapter

  require Logger

  def run(endpoint, %{"method" => method, "url" => url} = request, cookies) do
    uri = URI.parse(url)
    body = request["body"] || ""

    headers =
      for [k, v] <- request["headers"] || [],
          k = String.downcase(k),
          k not in ["cookie", "accept-encoding"],
          do: {k, v}

    headers =
      if cookies == %{},
        do: headers,
        else: [{"cookie", Enum.map_join(cookies, "; ", fn {k, v} -> "#{k}=#{v}" end)} | headers]

    state = %{owner: self(), ref: make_ref(), body: body}

    conn = %Plug.Conn{
      adapter: {__MODULE__, state},
      host: uri.host,
      port: uri.port,
      scheme: scheme(endpoint, uri),
      method: String.upcase(method),
      request_path: uri.path || "/",
      path_info: split_path(uri.path || "/"),
      query_string: uri.query || "",
      req_headers: headers,
      remote_ip: {127, 0, 0, 1},
      owner: self()
    }

    try do
      case conn.path_info do
        ["dev", "mailbox" | rest] when is_list(rest) ->
          if PhoenixBrowser.Mailbox.available?(),
            do: mailbox(conn, rest),
            else: endpoint.call(conn, endpoint.init([]))

        _ ->
          endpoint.call(conn, endpoint.init([]))
      end
    catch
      kind, reason ->
        Logger.error(Exception.format(kind, reason, __STACKTRACE__))
    end

    collect(state.ref)
  end

  # Swoosh's mailbox viewer over `PhoenixBrowser.Mailbox`, as the app would
  # have it under its dev routes.
  defp mailbox(conn, rest) do
    plug = Plug.Swoosh.MailboxPreview
    conn = %{conn | script_name: ["dev", "mailbox"], path_info: rest}
    plug.call(conn, plug.init(storage_driver: PhoenixBrowser.Mailbox))
  end

  # A prod config usually has `force_ssl`, whose Plug.SSL would redirect
  # every plain-http request. The request never leaves the tab, so it counts
  # as https for such an endpoint.
  defp scheme(endpoint, uri) do
    if endpoint.config(:force_ssl), do: :https, else: String.to_existing_atom(uri.scheme)
  end

  defp split_path(path) do
    for segment <- String.split(path, "/"), segment != "", do: URI.decode(segment)
  end

  # The response the endpoint sent, `{:upgrade, {handler, state, opts}}` if
  # it upgraded to a WebSocket, or a 500 if it crashed before either.
  defp collect(ref) do
    receive do
      {^ref, {:upgrade, args}} ->
        {:upgrade, args}

      {^ref, {:resp, status, headers, body}} ->
        reply(status, headers, body)

      {^ref, {:chunked, status, headers}} ->
        reply(status, headers, chunks(ref, []))
    after
      0 -> reply(500, [{"content-type", "text/plain"}], "Internal server error (see the console)")
    end
  end

  # Headers go to JavaScript as [name, value] pairs, and the body as base64
  # (see `PhoenixBrowser.Handler`).
  defp reply(status, headers, body) do
    %{
      "status" => status,
      "headers" => Enum.map(headers, fn {k, v} -> [k, v] end),
      "body" => Base.encode64(body)
    }
  end

  defp chunks(ref, acc) do
    receive do
      {^ref, {:chunk, data}} -> chunks(ref, [acc, data])
    after
      0 -> IO.iodata_to_binary(acc)
    end
  end

  ## Plug.Conn.Adapter

  @impl true
  def send_resp(state, status, headers, body) do
    send(state.owner, {state.ref, {:resp, status, headers, IO.iodata_to_binary(body)}})
    {:ok, nil, state}
  end

  @impl true
  def send_file(state, status, headers, path, offset, length) do
    data = File.read!(path)

    data =
      case length do
        :all -> binary_part(data, offset, byte_size(data) - offset)
        n -> binary_part(data, offset, n)
      end

    send_resp(state, status, headers, data)
  end

  @impl true
  def send_chunked(state, status, headers) do
    send(state.owner, {state.ref, {:chunked, status, headers}})
    {:ok, nil, state}
  end

  @impl true
  def chunk(state, data) do
    send(state.owner, {state.ref, {:chunk, IO.iodata_to_binary(data)}})
    :ok
  end

  @impl true
  def read_req_body(state, opts) do
    length = Keyword.get(opts, :length, 8_000_000)

    case state.body do
      body when byte_size(body) <= length ->
        {:ok, body, %{state | body: ""}}

      body ->
        {:more, binary_part(body, 0, length),
         %{state | body: binary_part(body, length, byte_size(body) - length)}}
    end
  end

  @impl true
  def inform(_state, _status, _headers), do: {:error, :not_supported}

  # The process that ran the request becomes the connection (see `run/3`).
  @impl true
  def upgrade(state, :websocket, args) do
    send(state.owner, {state.ref, {:upgrade, args}})
    {:ok, state}
  end

  def upgrade(_state, _protocol, _opts), do: {:error, :not_supported}

  @impl true
  def push(_state, _path, _headers), do: {:error, :not_supported}

  @impl true
  def get_peer_data(_state), do: %{address: {127, 0, 0, 1}, port: 0, ssl_cert: nil}

  @impl true
  def get_sock_data(_state), do: %{address: {127, 0, 0, 1}, port: 0}

  @impl true
  def get_ssl_data(_state), do: nil

  @impl true
  def get_http_protocol(_state), do: :"HTTP/1.1"
end
