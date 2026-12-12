defmodule CodeMySpecPreview.FakeBuilder do
  @moduledoc """
  The builder in tests. A source carrying `:fake`, `{:fake, test_pid, label}`
  or `{:generate, test_pid, label, :fake, :fake, :fake}`, makes a build that tells
  `test_pid` `{:building, build_pid, label}` and then does what it is sent:
  `{:finish, result}` returns `result`, `:crash` exits. Any other source
  goes to the real `CodeMySpecPreview.Builder`.
  """

  def build(_slug, {:fake, pid, label}), do: fake(pid, label)
  def build(_slug, {:generate, pid, label, :fake, :fake, :fake}), do: fake(pid, label)
  def build(slug, source), do: CodeMySpecPreview.Builder.build(slug, source)

  defp fake(pid, label) do
    send(pid, {:building, self(), label})

    receive do
      {:finish, result} -> result
      :crash -> exit(:boom)
    end
  end
end
