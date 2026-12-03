defmodule PhoenixBrowser.WebSocket do
  @moduledoc """
  A WebSocket between the app's page and its endpoint, both in this tab.

  A Service Worker can't answer WebSockets, so the app frame's `WebSocket`
  is replaced (`__ws.js`) by one that hands its frames to the host page
  (`__host.js`), and the host to this VM. The handshake is an ordinary
  request to `PhoenixBrowser.Handler`, with `"websocket"` set to the
  socket's id: it runs through the endpoint, and when the endpoint upgrades
  it (Phoenix's socket transport, through `WebSockAdapter`), the process
  that ran it becomes the connection, as Bandit's would.

  The connection calls the `WebSock` handler with the page's frames, which
  arrive as `{:wasm, %{"op" => "text" | "binary" | "close", "data" => ...}}`,
  and with every other message it gets. Frames for the page go out with
  `Popcorn.JS.send/1` as `%{"phoenix_browser_ws" => id, "op" => ...}`,
  with the data base64-encoded: a binary reaches JavaScript as a string, and
  a text frame (a LiveView diff is JSON) has many characters that Popcorn
  would escape, losing memory for each one (see `PhoenixBrowser.Handler`).
  """

  require Logger

  @doc """
  Replies to `from` with `%{"websocket" => pid}` and runs the connection
  until either side closes it. Called in the process that ran the handshake.
  """
  def run({handler, state, _opts}, id, from) do
    GenServer.reply(from, %{"websocket" => self()})

    try do
      handle(handler.init(state), handler, id)
    catch
      kind, reason ->
        Logger.error(Exception.format(kind, reason, __STACKTRACE__))
        out(id, "close", 1011)
    end
  end

  defp loop(handler, state, id) do
    receive do
      {:wasm, %{"op" => "close"}} ->
        handler.terminate(:remote, state)

      {:wasm, %{"op" => op, "data" => data}} when op in ["text", "binary"] ->
        handle(handler.handle_in({data, opcode: String.to_existing_atom(op)}, state), handler, id)

      message ->
        handle(handler.handle_info(message, state), handler, id)
    end
  end

  defp handle(result, handler, id) do
    case result do
      {:ok, state} -> loop(handler, state, id)
      {:push, frames, state} -> push(frames, id) && loop(handler, state, id)
      {:reply, _status, frames, state} -> push(frames, id) && loop(handler, state, id)
      {:stop, reason, state} -> stop(handler, reason, nil, [], state, id)
      {:stop, reason, close, state} -> stop(handler, reason, close, [], state, id)
      {:stop, reason, close, frames, state} -> stop(handler, reason, close, frames, state, id)
    end
  end

  defp stop(handler, reason, close, frames, state, id) do
    push(frames, id)

    code =
      case close do
        {code, _detail} -> code
        code when is_integer(code) -> code
        _ -> if reason == :normal, do: 1000, else: 1011
      end

    out(id, "close", code)
    handler.terminate(reason, state)
  end

  defp push(frames, id) do
    for frame <- List.wrap(frames) do
      case frame do
        {:text, data} -> out(id, "text", data |> IO.iodata_to_binary() |> Base.encode64())
        {:binary, data} -> out(id, "binary", data |> IO.iodata_to_binary() |> Base.encode64())
        # Pings and pongs keep a network connection alive; there's none here.
        _ -> :ok
      end
    end
  end

  defp out(id, op, data) do
    Popcorn.JS.send(%{"phoenix_browser_ws" => id, "op" => op, "data" => data})
  end
end
