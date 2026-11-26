defmodule CodeMySpecPreviewWeb.PageController do
  use CodeMySpecPreviewWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
