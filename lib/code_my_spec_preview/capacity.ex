defmodule CodeMySpecPreview.Capacity do
  @moduledoc """
  Keeps the server inside its memory and disk.

  **Memory.** An app never builds twice at once (`Builds.AppServer`), and a
  build of any app waits here for a slot. A build starts at once when
  nothing else is building; next to others, only while the server has
  `:build_memory_mb` available, `:max_builds` at most, and not until
  10 s after the last one started, so that one's memory
  shows before the next is judged. Waiting builds start in the order they
  asked; memory is checked again every few seconds.

  Available memory is Linux's `MemAvailable`, or what's left under the
  container's limit if that is less. Where neither can be read (macOS),
  only `:max_builds` applies.

  **Disk.** When `:max_disk_percent` is set, every minute: while the disk
  holding the work dir is fuller than that, the app built longest ago is
  deleted (`Builds.delete/1`), never one that is building or waiting to.
  Then, when nothing is building, stored files no app's release uses go
  (`Store.collect_garbage!/0`).
  """
  use GenServer

  require Logger

  alias CodeMySpecPreview.{Builds, Config, Store}

  @settle_ms 10_000
  @retry_ms 3_000
  @housekeeping_ms 60_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Asks for a build slot for the calling process, which gets
  `{CodeMySpecPreview.Capacity, :go}` when it has one. It holds the slot
  until `release/0` or until it exits.
  """
  def request, do: GenServer.cast(__MODULE__, {:request, self()})

  @doc "Gives back the calling process's slot, or its place in the queue."
  def release, do: GenServer.cast(__MODULE__, {:release, self()})

  @doc "Runs `fun` in the calling process once it has a slot."
  def with_slot(fun) do
    request()

    receive do
      {__MODULE__, :go} -> :ok
    end

    try do
      fun.()
    after
      release()
    end
  end

  @doc "Running builds, queued builds, available memory and disk use, for a status check."
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "MB of memory available to start a build with, or nil where it can't be read."
  def available_mb do
    [meminfo_mb(), cgroup_mb()] |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
  end

  @doc "How full, in percent, the disk holding `dir` is."
  def disk_percent(dir) do
    {out, 0} = System.cmd("df", ["-Pk", dir])
    [_header, line | _] = String.split(out, "\n", trim: true)
    line |> String.split() |> Enum.at(4) |> String.trim_trailing("%") |> String.to_integer()
  end

  @impl true
  def init(nil) do
    if Config.get(:max_disk_percent), do: schedule(:housekeeping, @housekeeping_ms)
    {:ok, %{running: %{}, waiting: [], last_start: nil, dirty: true, retry: false}}
  end

  @impl true
  def handle_cast({:request, pid}, state) do
    if Map.has_key?(state.running, pid) or Enum.any?(state.waiting, &(elem(&1, 0) == pid)) do
      {:noreply, state}
    else
      ref = Process.monitor(pid)
      {:noreply, grant(%{state | waiting: state.waiting ++ [{pid, ref}]})}
    end
  end

  def handle_cast({:release, pid}, state), do: {:noreply, drop(state, pid)}

  @impl true
  def handle_call(:status, _from, state) do
    reply = %{
      running: map_size(state.running),
      waiting: length(state.waiting),
      available_mb: available_mb(),
      disk_percent: disk_percent(work_dir())
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, state), do: {:noreply, drop(state, pid)}

  def handle_info(:retry, state), do: {:noreply, grant(%{state | retry: false})}

  def handle_info(:housekeeping, state) do
    schedule(:housekeeping, @housekeeping_ms)
    {:noreply, housekeeping(state)}
  end

  defp drop(state, pid) do
    case Map.pop(state.running, pid) do
      {nil, _} ->
        {gone, waiting} = Enum.split_with(state.waiting, &(elem(&1, 0) == pid))
        for {_, ref} <- gone, do: Process.demonitor(ref, [:flush])
        grant(%{state | waiting: waiting})

      {ref, running} ->
        Process.demonitor(ref, [:flush])
        grant(%{state | running: running, dirty: true})
    end
  end

  # Starts waiting builds while there's room, oldest first.
  defp grant(%{waiting: []} = state), do: state

  defp grant(%{waiting: [{pid, ref} | rest]} = state) do
    if room?(state) do
      send(pid, {__MODULE__, :go})
      now = System.monotonic_time(:millisecond)

      grant(%{
        state
        | waiting: rest,
          running: Map.put(state.running, pid, ref),
          last_start: now
      })
    else
      retry_later(state)
    end
  end

  defp room?(%{running: running}) when map_size(running) == 0, do: true

  defp room?(state) do
    since = System.monotonic_time(:millisecond) - state.last_start
    settle = Application.get_env(:code_my_spec_preview, :build_settle_ms, @settle_ms)
    available = available_mb()

    map_size(state.running) < Config.get(:max_builds) and since >= settle and
      (available == nil or available >= Config.get(:build_memory_mb))
  end

  defp retry_later(%{retry: true} = state), do: state

  defp retry_later(state) do
    Process.send_after(self(), :retry, @retry_ms)
    %{state | retry: true}
  end

  defp housekeeping(state) do
    busy = Enum.map(Map.keys(state.running) ++ Enum.map(state.waiting, &elem(&1, 0)), &slug_of/1)
    culled = cull(Config.get(:max_disk_percent), busy)
    state = if culled > 0, do: %{state | dirty: true}, else: state

    if state.dirty and state.running == %{} do
      {objects, bytes} = Store.collect_garbage!()

      if objects > 0,
        do: Logger.info("removed #{objects} unused files (#{div(bytes, 1_048_576)} MB)")

      %{state | dirty: false}
    else
      state
    end
  rescue
    error ->
      Logger.error("housekeeping failed: " <> Exception.format(:error, error, __STACKTRACE__))
      state
  end

  # Deletes the apps built longest ago while the disk is fuller than
  # `max`. Returns how many it deleted.
  defp cull(max, busy, count \\ 0) do
    percent = disk_percent(work_dir())

    with true <- percent > max,
         [slug | _] <- apps_oldest_first() -- busy do
      Logger.warning("disk #{percent}% full (limit #{max}%): deleting #{slug}, built longest ago")
      Builds.delete(slug)
      cull(max, busy, count + 1)
    else
      _ -> count
    end
  end

  defp apps_oldest_first do
    work_apps = Path.join(work_dir(), "apps")

    (Store.apps() ++ ls(work_apps))
    |> Enum.uniq()
    |> Enum.filter(&Builds.valid_slug?/1)
    |> Enum.sort_by(fn slug ->
      Store.built_at(slug) || mtime(Path.join(work_apps, slug))
    end)
  end

  defp slug_of(pid) do
    case Registry.keys(Builds.registry(), pid) do
      [slug] -> slug
      _ -> nil
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _} -> 0
    end
  end

  defp work_dir do
    dir = Config.get(:work_dir)
    File.mkdir_p!(dir)
    dir
  end

  defp schedule(message, ms), do: Process.send_after(self(), message, ms)

  defp meminfo_mb do
    with {:ok, text} <- File.read("/proc/meminfo"),
         [_, kb] <- Regex.run(~r/^MemAvailable:\s+(\d+) kB/m, text) do
      div(String.to_integer(kb), 1024)
    else
      _ -> nil
    end
  end

  # cgroup v2: this container's limit minus what it uses.
  defp cgroup_mb do
    with {:ok, max} <- File.read("/sys/fs/cgroup/memory.max"),
         {max, _} <- Integer.parse(max),
         {:ok, current} <- File.read("/sys/fs/cgroup/memory.current"),
         {current, _} <- Integer.parse(current) do
      div(max - current, 1_048_576)
    else
      _ -> nil
    end
  end
end
