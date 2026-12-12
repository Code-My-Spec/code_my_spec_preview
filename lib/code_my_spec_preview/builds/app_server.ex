defmodule CodeMySpecPreview.Builds.AppServer do
  @moduledoc """
  One app's build queue: the running build and its callers, plus at most one
  queued build (the newest source) and everyone waiting for it.

  A queued build starts when the running one is done and
  `CodeMySpecPreview.Capacity` gives it a slot; `running` is `:waiting`
  until then.
  """
  use GenServer, restart: :transient

  alias CodeMySpecPreview.{Builder, Builds, Capacity, Config}

  def start_link(slug), do: GenServer.start_link(__MODULE__, slug, name: Builds.via(slug))

  @impl true
  def init(slug), do: {:ok, %{slug: slug, running: nil, callers: [], queued: nil}}

  @impl true
  def handle_call(:delete, _from, state) do
    with {ref, pid, _} <- state.running do
      Process.exit(pid, :kill)
      # Gone before its files are removed.
      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    waiting = if state.queued, do: elem(state.queued, 1), else: []
    reply = {:error, %{step: "deleted", output: "The app was deleted."}}
    Builds.remove!(state.slug)
    for from <- state.callers ++ waiting, do: GenServer.reply(from, reply)
    {:stop, :normal, :ok, state}
  end

  def handle_call({:build, source}, from, %{running: nil} = state) do
    Capacity.request()
    {:noreply, %{state | running: :waiting, queued: {source, [from]}}}
  end

  def handle_call({:build, source}, from, %{queued: queued} = state) do
    {source, waiting} =
      case queued do
        nil -> {source, []}
        {older, waiting} -> {newer(older, source), waiting}
      end

    {:noreply, %{state | queued: {source, [from | waiting]}}}
  end

  # The newest source, except that a generate never gives way to a plain
  # build: it builds main too, and its callers wait to have the app made.
  defp newer(older, source) do
    if generate?(older) and not generate?(source), do: older, else: source
  end

  defp generate?({:synced, _url, source}), do: generate?(source)
  defp generate?({:generate, _, _, _, _, _}), do: true
  defp generate?(_source), do: false

  @impl true
  def handle_info({Capacity, :go}, %{running: :waiting, queued: {source, callers}} = state) do
    {:noreply, start(%{state | callers: callers, queued: nil}, source)}
  end

  def handle_info({ref, result}, %{running: {ref, _, started}} = state) do
    Process.demonitor(ref, [:flush])
    Capacity.release()
    reply_all(state, result, started)

    case state.queued do
      nil ->
        {:noreply, %{state | running: nil, callers: []}}

      _ ->
        Capacity.request()
        {:noreply, %{state | running: :waiting, callers: []}}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{running: {ref, _, _}} = state) do
    handle_info(
      {ref, {:error, %{step: "build", output: "Build crashed: #{inspect(reason)}"}}},
      state
    )
  end

  defp start(state, source) do
    task =
      Task.Supervisor.async_nolink(CodeMySpecPreview.TaskSupervisor, fn ->
        Application.get_env(:code_my_spec_preview, :builder, Builder).build(state.slug, source)
      end)

    %{state | running: {task.ref, task.pid, System.monotonic_time(:millisecond)}}
  end

  defp reply_all(state, result, started) do
    build_ms = System.monotonic_time(:millisecond) - started

    reply =
      case result do
        {:ok, %{release: release, warnings: warnings} = result} ->
          Phoenix.PubSub.broadcast(
            CodeMySpecPreview.PubSub,
            Builds.topic(state.slug),
            {:built, release}
          )

          {:ok,
           %{
             preview_url: Config.preview_url(state.slug),
             build_ms: build_ms,
             warnings: warnings,
             release: release,
             generated: Map.get(result, :generated, false)
           }}

        {:error, error} ->
          {:error, error}
      end

    for from <- state.callers, do: GenServer.reply(from, reply)
  end
end
