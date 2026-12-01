defmodule PhoenixBrowser.PgSocket do
  @moduledoc """
  A TCP socket for Postgrex that talks to PGlite in the page, so the app's
  unchanged Repo (`Ecto.Adapters.Postgres`) runs against a Postgres that lives
  in the browser and persists to IndexedDB.

  Postgrex connects with `:gen_tcp.connect(host, port, opts)`; the
  `{:tcp_module, PhoenixBrowser.PgSocket}` socket option makes gen_tcp call
  `connect/4` here, which returns a `{:"$inet", PhoenixBrowser.PgSocket, pid}`
  socket. gen_tcp and inet send every later call on that socket (send, recv,
  setopts, ...) back to this module.

  Each `send` hands the bytes to PGlite's wire protocol
  (`execProtocolRaw`) and buffers its answer, which Postgrex then reads with
  `recv` or receives as `{:tcp, socket, data}` in `active: :once` mode.

  PGlite has a single session, so the repo must use `pool_size: 1`.
  """
  use GenServer
  import Kernel, except: [send: 2]

  @js """
  ({ data }) => window.PhoenixBrowserPG.raw(data)
  """

  ## gen_tcp's tcp_module callbacks

  def getaddrs(_address, _timer), do: {:ok, [{127, 0, 0, 1}]}
  def getserv(port) when is_integer(port), do: {:ok, port}
  def getserv(_), do: {:ok, 5432}

  def connect(_ip, _port, opts, _timeout) do
    {:ok, pid} = GenServer.start(__MODULE__, {self(), Keyword.get(opts, :active, false)})
    {:ok, socket(pid)}
  end

  def send({:"$inet", __MODULE__, pid} = socket, data) do
    case IO.iodata_to_binary(data) do
      "" ->
        :ok

      bytes ->
        case Popcorn.JS.run(@js, %{data: Base.encode64(bytes)}, timeout: 120_000) do
          {:ok, reply} ->
            GenServer.call(pid, {:incoming, socket, Base.decode64!(reply)})

          {:error, reason} ->
            require Logger
            Logger.error("PGlite: #{inspect(reason)}")
            {:error, :closed}
        end
    end
  catch
    :exit, _ -> {:error, :closed}
  end

  def recv({:"$inet", __MODULE__, pid}, length, timeout) do
    GenServer.call(pid, {:recv, length}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  def recv(socket, length), do: recv(socket, length, :infinity)

  def setopts({:"$inet", __MODULE__, pid} = socket, opts) do
    GenServer.call(pid, {:setopts, socket, opts})
  catch
    :exit, _ -> {:error, :einval}
  end

  def getopts(_socket, opts) do
    {:ok,
     for opt <- opts do
       case opt do
         opt when opt in [:sndbuf, :recbuf, :buffer] -> {opt, 65_536}
         :active -> {:active, false}
         opt -> {opt, false}
       end
     end}
  end

  def peername(_socket), do: {:ok, {{127, 0, 0, 1}, 5432}}
  def sockname(_socket), do: {:ok, {{127, 0, 0, 1}, 0}}
  def port(_socket), do: {:ok, 5432}

  def controlling_process({:"$inet", __MODULE__, pid}, owner) do
    GenServer.call(pid, {:owner, owner})
  catch
    :exit, _ -> {:error, :closed}
  end

  def shutdown(socket, _how), do: close(socket)

  def close({:"$inet", __MODULE__, pid}) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  defp socket(pid), do: {:"$inet", __MODULE__, pid}

  ## Socket process: the buffer of PGlite's replies not yet read

  @impl true
  def init({owner, active}) do
    ref = Process.monitor(owner)
    {:ok, %{owner: owner, monitor: ref, active: active, buffer: "", waiting: nil}}
  end

  @impl true
  def handle_call({:incoming, socket, data}, _from, state) do
    {:reply, :ok, deliver(socket, %{state | buffer: state.buffer <> data})}
  end

  def handle_call({:recv, length}, from, state) do
    {:noreply, answer_recv(%{state | waiting: {from, length}})}
  end

  def handle_call({:setopts, socket, opts}, _from, state) do
    state =
      case Keyword.fetch(opts, :active) do
        {:ok, active} -> deliver(socket, %{state | active: active})
        :error -> state
      end

    {:reply, :ok, state}
  end

  def handle_call({:owner, owner}, _from, state) do
    Process.demonitor(state.monitor, [:flush])
    {:reply, :ok, %{state | owner: owner, monitor: Process.monitor(owner)}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :normal, state}

  # Active mode: hand everything buffered to the owner as one message.
  defp deliver(socket, %{active: active, buffer: buffer} = state)
       when active != false and buffer != "" do
    Kernel.send(state.owner, {:tcp, socket, buffer})
    active = if active == :once, do: false, else: active
    answer_recv(%{state | active: active, buffer: ""})
  end

  defp deliver(_socket, state), do: answer_recv(state)

  # Passive mode: answer a waiting recv once enough is buffered.
  defp answer_recv(%{waiting: {from, 0}, buffer: buffer} = state) when buffer != "" do
    GenServer.reply(from, {:ok, buffer})
    %{state | waiting: nil, buffer: ""}
  end

  defp answer_recv(%{waiting: {from, length}, buffer: buffer} = state)
       when length > 0 and byte_size(buffer) >= length do
    <<data::binary-size(^length), rest::binary>> = buffer
    GenServer.reply(from, {:ok, data})
    %{state | waiting: nil, buffer: rest}
  end

  defp answer_recv(state), do: state
end
