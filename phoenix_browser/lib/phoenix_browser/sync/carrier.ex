defmodule PhoenixBrowser.Sync.Carrier do
  @moduledoc """
  Carries the app's changes between this browser's database and everything
  else. The database does the syncing itself (`PgliteSync`); this process
  holds no data and only moves entries:

    * to and from the person's other devices, over the page's peer
      connections (`window.PhoenixBrowserSync`, priv/static/__sync.js);
    * the platform's log, a peer that is always on (`POST /space/:id/log`),
      sealed so the platform can't read it;
    * the app's own server, which holds tables and decides
      (`POST /space/:id/sync`).

  Which of the last two, if either, the platform says each round (how the
  app is hosted). It runs every few seconds and right after a request that
  may have written (`wrote/0`), and does nothing until the build names a
  sync platform and the person has signed in to it.

  When changes arrive from elsewhere the page is told
  (`PhoenixBrowserSync.changed`), which shows them.
  """
  use GenServer
  require Logger

  alias PhoenixBrowser.Sync.Seal

  @name :phoenix_browser_sync
  @tick 4_000
  @batch 500

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: @name)

  @doc "Starts carrying, once the database is migrated. Safe to call again."
  def start, do: GenServer.cast(@name, :start)

  @doc "The app may have written something: carry it now."
  def wrote, do: GenServer.cast(@name, :wrote)

  @impl true
  def init(nil) do
    {:ok,
     %{
       repo: nil,
       id: nil,
       # Devices on another version of the schema would apply the same log differently.
       version: nil,
       # What the platform's log holds, once it has said.
       have: nil,
       # The space's keys, once the log has given them.
       keys: nil,
       # The log asked for a checkpoint.
       compact?: false
     }}
  end

  @impl true
  def handle_cast(:start, %{repo: nil} = state) do
    case Application.get_env(PhoenixBrowser.otp_app(), :ecto_repos, []) do
      [repo | _] ->
        state = %{state | repo: repo}
        %{"id" => id} = PgliteSync.status(query(state))
        send(self(), :tick)
        {:noreply, %{state | id: id, version: version(state)}}

      [] ->
        {:noreply, state}
    end
  rescue
    # Sync isn't installed (PhoenixBrowser.Sync.setup failed): this device is on its own.
    _ -> {:noreply, %{state | repo: nil}}
  end

  def handle_cast(:start, state), do: {:noreply, state}

  def handle_cast(:wrote, %{id: nil} = state), do: {:noreply, state}
  def handle_cast(:wrote, state), do: {:noreply, exchange_all(state)}

  @impl true
  # From another device, through the page.
  def handle_call(%{"peer" => json}, _from, %{id: id} = state) when is_binary(id) do
    state =
      case JSON.decode(json) do
        # The relay said what time it is.
        {:ok, %{"relay" => true, "now" => now}} ->
          clock(state, now)

        {:ok, %{"from" => from, "version" => version} = message}
        when from != id and version == state.version ->
          if message["to"] in [nil, id], do: peer_message(message, state), else: state

        _ ->
          state
      end

    {:reply, %{"ok" => true}, state}
  end

  def handle_call(_message, _from, state), do: {:reply, %{"ok" => false}, state}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick)
    {:noreply, exchange_all(state)}
  end

  def handle_info(:flush, state), do: {:noreply, exchange_all(state)}
  def handle_info(_message, state), do: {:noreply, state}

  # One round with everyone.
  defp exchange_all(state) do
    case js("() => window.PhoenixBrowserSync.status()", %{}) do
      {:ok, %{"configured" => true, "signedIn" => true} = status} ->
        state = clock(state, status["now"])

        state =
          case status["hosting"] do
            "server" -> sync_server(state)
            "log" -> sync_log(state)
            _ -> state
          end

        post(%{"vector" => PgliteSync.vector(query(state))}, nil, state)
        state

      _off ->
        state
    end
  rescue
    error ->
      Logger.error("Sync round failed: " <> Exception.format(:error, error, __STACKTRACE__))
      state
  end

  # A device whose clock is far off stamps by the platform's from here on.
  defp clock(state, now) when is_integer(now) do
    PgliteSync.clock(query(state), now)
    state
  end

  defp clock(state, _unknown), do: state

  ## The app's own server: it holds the tables and decides

  defp sync_server(state) do
    request = PgliteSync.request(query(state), @batch)

    with {:ok, text} when text not in ["version", "unauthorized", "gone"] <-
           exchange("sync", Map.put(request, "version", state.version)),
         {:ok, reply} <- JSON.decode(text),
         state = clock(state, reply["now"]),
         {:ok, summary} <- PgliteSync.absorb(query(state), reply) do
      # A long log or a long answer takes several rounds: go on at once.
      if request["pull"] == false or PgliteSync.status(query(state))["more"] == true,
        do: send(self(), :flush)

      if summary.rows + summary.deleted + summary.rejected > 0, do: changed()
      state
    else
      _ -> state
    end
  end

  ## The platform's log: the same exchange as with a peer, over HTTP, sealed
  #
  # The first round only asks; after that this device knows what the log
  # holds and has the space's keys, and sends what is missing there.
  defp sync_log(state) do
    query = query(state)
    ready? = state.have != nil and state.keys != nil
    # The log asked for a checkpoint (it has grown): this round sends one,
    # of everything held here, and nothing else.
    made = if state.compact? and ready?, do: PgliteSync.checkpoint(query)
    plain = if ready? and !made, do: PgliteSync.entries_for(query, state.have, @batch), else: []
    status = PgliteSync.status(query)

    result =
      with {:ok, sealed} <- seal(plain, state.keys),
           {:ok, checkpoint} <- seal_checkpoint(made, state.keys),
           request =
             Map.merge(checkpoint, %{
               "version" => state.version,
               "vector" => status["vector"],
               "entries" => sealed,
               "keys" => state.keys && state.keys["current"],
               "at" => status["checkpoint"]
             }),
           {:ok, text} when text not in ["version", "unauthorized", "gone"] <-
             exchange("log", request),
           {:ok, %{"entries" => theirs, "vector" => have} = reply} <- JSON.decode(text),
           keys = reply["keys"] || state.keys,
           {:ok, opened} <- Seal.open(theirs, keys) do
        state = clock(state, reply["now"])
        # The log took the checkpoint: this device now starts at it too.
        mine = if made && reply["took"] == true, do: [elem(made, 0)], else: []

        with {:ok, merged} <- PgliteSync.merge(query, mine ++ opened),
             do: {:ok, state, merged, have, length(theirs), keys, reply}
      end

    case result do
      {:ok, state, merged, have, got, keys, reply} ->
        caught_up? = got < @batch
        compact? = reply["compact"] == true and caught_up? and made == nil

        # More to fetch, a checkpoint to make, or the log just said what it
        # lacks or gave the keys: go on at once.
        if not caught_up? or compact? or
             ((have != state.have or keys != state.keys or made != nil) and
                PgliteSync.entries_for(query, have, 1) != []),
           do: send(self(), :flush)

        if merged.added > 0, do: changed()
        %{state | have: have, keys: keys, compact?: compact?}

      # A key version this device wasn't given: ask for the keys again.
      {:error, :key} ->
        %{state | keys: nil}

      # Not hosted this way any more: what the log said it holds is stale.
      {:ok, "gone"} ->
        %{state | have: nil}

      _ ->
        state
    end
  end

  # Nothing to seal needs no keys: the first round has neither.
  defp seal([], _keys), do: {:ok, []}
  defp seal(entries, keys), do: Seal.seal(entries, keys)

  defp seal_checkpoint({entry, covers}, keys) do
    with {:ok, [sealed]} <- Seal.seal([entry], keys),
         do: {:ok, %{"checkpoint" => %{"entry" => sealed, "covers" => covers}}}
  end

  defp seal_checkpoint(nil, _keys), do: {:ok, %{}}

  defp exchange(path, request) do
    js("({path, body}) => window.PhoenixBrowserSync.post(path, body)", %{
      path: path,
      body: JSON.encode!(request)
    })
  end

  ## Other devices
  #
  # Three messages, all optional parts of one shape:
  #   {vector}            "this is what I have" (to everyone)
  #   {entries, vector}   "here is what you lack, and what I have" (the answer)
  #   {entries}           "and here is what you lack" (closing the round)
  #
  # Entries come a batch at a time. Whoever gets a full one asks again.

  defp peer_message(%{"entries" => entries} = message, state) when is_list(entries) do
    query = query(state)

    case PgliteSync.merge(query, entries) do
      {:ok, merged} ->
        if merged.added > 0, do: changed()
        owed = is_map(message["vector"]) && PgliteSync.entries_for(query, message["vector"], @batch)
        if owed not in [false, []], do: post(%{"entries" => owed}, message["from"], state)

        if length(entries) >= @batch,
          do: post(%{"vector" => PgliteSync.vector(query)}, message["from"], state)

        state

      :error ->
        state
    end
  end

  defp peer_message(%{"vector" => theirs} = message, state) when is_map(theirs) do
    query = query(state)
    mine = PgliteSync.vector(query)
    entries = PgliteSync.entries_for(query, theirs, @batch)

    if entries != [] or mine != theirs,
      do: post(%{"entries" => entries, "vector" => mine}, message["from"], state)

    state
  end

  defp peer_message(_message, state), do: state

  defp post(message, to, state) do
    json =
      message
      |> Map.merge(%{"from" => state.id, "to" => to, "version" => state.version})
      |> JSON.encode!()

    js("({json}) => window.PhoenixBrowserSync.send(json)", %{json: json})
  end

  defp changed, do: js("() => window.PhoenixBrowserSync.changed()", %{})

  defp js(code, args), do: Popcorn.JS.run(code, args, timeout: 30_000)

  defp query(%{repo: repo}),
    do: fn sql, params -> Ecto.Adapters.SQL.query(repo, sql, params, log: false) end

  # The newest migration that ran here: devices sync only with the same one.
  defp version(state) do
    case query(state).("select coalesce(max(version), 0) from schema_migrations", []) do
      {:ok, %{rows: [[version]]}} -> version
      _ -> 0
    end
  end
end
