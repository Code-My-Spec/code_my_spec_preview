defmodule CodeMySpecPreviewWeb.ConnCase do
  @moduledoc """
  Compatibility shim: Phoenix generators emit `use CodeMySpecPreviewWeb.ConnCase`.
  The real case module is `CodeMySpecPreviewTest.ConnCase` — forward to it.

  `mix phx.gen.auth` / `phx.gen.live` / `phx.gen.html` hardcode the default
  case-module names in every test they emit; without this shim their output
  does not compile. Newly generated tests compile as-emitted — normalize them
  to the `CodeMySpecPreviewTest.*` names whenever you next touch them.
  """
  defmacro __using__(opts) do
    quote do
      use CodeMySpecPreviewTest.ConnCase, unquote(opts)
    end
  end
end
