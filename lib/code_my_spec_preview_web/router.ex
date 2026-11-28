defmodule CodeMySpecPreviewWeb.Router do
  use CodeMySpecPreviewWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  # CodeMySpec's build tool, authenticated in the controller with the shared
  # secret. Previews never reach this router: PreviewPlug answers every
  # request on a preview host in the endpoint.
  scope "/api", CodeMySpecPreviewWeb do
    pipe_through :api

    post "/apps/:slug/builds", BuildController, :create
    post "/apps/:slug/generate", BuildController, :generate
    delete "/apps/:slug", BuildController, :delete
  end
end
