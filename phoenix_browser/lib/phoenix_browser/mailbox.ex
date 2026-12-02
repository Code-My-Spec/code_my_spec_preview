defmodule PhoenixBrowser.Mailbox do
  @moduledoc """
  Where the app's Swoosh mailers deliver in the browser, shown at
  `/dev/mailbox`.

  Swoosh's own local storage registers under `:global`, which the browser's
  BEAM doesn't have. This runs the same storage (Swoosh's `Memory` server)
  under a local name, as a `storage_driver` for `Swoosh.Adapters.Local`.
  Mail lives as long as the tab's VM.
  """

  @memory Swoosh.Adapters.Local.Storage.Memory

  def available?, do: Code.ensure_loaded?(@memory)

  def child_spec(_) do
    %{id: __MODULE__, start: {GenServer, :start_link, [@memory, [], [name: __MODULE__]]}}
  end

  def push(email), do: GenServer.call(__MODULE__, {:push, email})
  def pop, do: GenServer.call(__MODULE__, :pop)
  def get(id), do: GenServer.call(__MODULE__, {:get, id})
  def all, do: GenServer.call(__MODULE__, :all)
  def delete_all, do: GenServer.call(__MODULE__, :delete_all)
end
