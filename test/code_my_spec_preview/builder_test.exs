defmodule CodeMySpecPreview.BuilderTest do
  use ExUnit.Case, async: true

  alias CodeMySpecPreview.Builder

  test "warnings/1 returns each warning block once, without the rest of the output" do
    output = """
    ==> local
    Compiling 1 file (.ex)
        warning: variable "x" is unused
        │
     25 │     x = 1
        │     ~
        │
        └─ (local 0.1.0) lib/hello_local.ex:25:5: HelloLocal.render/1

    Generated local app
        warning: variable "x" is unused
        │
     25 │     x = 1
        │     ~
        │
        └─ lib/hello_local.ex:25:5: HelloLocal.render/1
    Cooked 48 applications
    """

    assert [warning] = Builder.warnings(output)
    assert warning =~ ~s(warning: variable "x" is unused)
    assert warning =~ "lib/hello_local.ex:25:5"
    refute warning =~ "Generated"
  end

  test "warnings/1 ignores lines that only mention a warning" do
    assert Builder.warnings("ld: warning: -undefined suppress is deprecated\nok\n") == []
  end
end
