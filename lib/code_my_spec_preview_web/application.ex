defmodule CodeMySpecPreviewWeb.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  #
  # This module lives in the WEB namespace, not CodeMySpecPreview. It
  # supervises both the Repo and the Endpoint, so hosting it under
  # CodeMySpecPreview would make the core namespace depend on the web one
  # and violate the boundary declared in lib/code_my_spec_preview.ex.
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
        {Task.Supervisor, name: CodeMySpecPreview.TaskSupervisor}
      ] ++
        CodeMySpecPreview.Builds.child_specs() ++
        [
          # Start to serve requests, typically the last entry
          CodeMySpecPreviewWeb.Endpoint
        ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: CodeMySpecPreviewWeb.Supervisor]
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
