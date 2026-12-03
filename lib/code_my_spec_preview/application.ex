defmodule CodeMySpecPreview.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        CodeMySpecPreviewWeb.Telemetry,
        {DNSCluster,
         query: Application.get_env(:code_my_spec_preview, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: CodeMySpecPreview.PubSub},
        CodeMySpecPreview.Store,
        {Task.Supervisor, name: CodeMySpecPreview.TaskSupervisor},
        CodeMySpecPreview.Capacity
      ] ++
        CodeMySpecPreview.Builds.child_specs() ++
        [
          Supervisor.child_spec(
            {Task,
             fn ->
               CodeMySpecPreview.Capacity.with_slot(&CodeMySpecPreview.Builder.build_seed/0)
             end},
            id: :seed,
            restart: :temporary
          ),
          # Start to serve requests, typically the last entry
          CodeMySpecPreviewWeb.Endpoint
        ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: CodeMySpecPreview.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    CodeMySpecPreviewWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
