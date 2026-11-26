defmodule CodeMySpecPreview.DataCase do
  @moduledoc """
  Compatibility shim: Phoenix generators emit `use CodeMySpecPreview.DataCase`.
  The real case module is `CodeMySpecPreviewTest.DataCase` — forward to it.

  See `CodeMySpecPreviewWeb.ConnCase` for the rationale.
  """
  defmacro __using__(opts) do
    quote do
      use CodeMySpecPreviewTest.DataCase, unquote(opts)
    end
  end
end
