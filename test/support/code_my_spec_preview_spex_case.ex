defmodule CodeMySpecPreviewSpex.Case do
  @moduledoc """
  Base case for spex (BDD spec) tests.

  Wires up Phoenix.ConnTest for HTTP assertions, Phoenix.LiveViewTest
  for driving LiveViews, the SexySpex DSL (spex/scenario/given_/when_/then_),
  and the DB sandbox.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint CodeMySpecPreviewWeb.Endpoint

      use CodeMySpecPreviewWeb, :verified_routes
      use SexySpex

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import CodeMySpecPreviewSpex.Case
    end
  end

  # This app has no database (generated with --no-ecto), so there is no
  # SQL sandbox to own.
  setup _tags do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
