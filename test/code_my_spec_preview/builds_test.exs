defmodule CodeMySpecPreview.BuildsTest do
  # Builds.AppServer's queue, with CodeMySpecPreview.FakeBuilder: each build
  # reports to the test and waits to be told how to end.
  use ExUnit.Case, async: true

  alias CodeMySpecPreview.Builds

  defp slug, do: "q-#{System.unique_integer([:positive])}"

  defp request(slug, source), do: Task.async(fn -> Builds.build(slug, source) end)

  defp fake(label), do: {:fake, self(), label}

  # Waits until the app's server has queued `n` callers for its next build.
  defp wait_queued(slug, n) do
    [{pid, _}] = Registry.lookup(Builds.registry(), slug)

    case :sys.get_state(pid).queued do
      {_, waiting} when length(waiting) == n -> :ok
      _ -> wait_queued(slug, n)
    end
  end

  test "requests during a build share one next build, with the newest source" do
    slug = slug()
    first = request(slug, fake(1))
    assert_receive {:building, build1, 1}, 5_000

    later =
      for n <- 2..4 do
        task = request(slug, fake(n))
        wait_queued(slug, n - 1)
        task
      end

    send(build1, {:finish, {:error, %{step: "one"}}})
    assert Task.await(first) == {:error, %{step: "one"}}

    assert_receive {:building, build2, 4}, 5_000
    send(build2, {:finish, {:error, %{step: "two"}}})
    for task <- later, do: assert(Task.await(task) == {:error, %{step: "two"}})

    refute_receive {:building, _, _}, 100
  end

  test "a queued generate is not replaced by a later plain build" do
    slug = slug()
    first = request(slug, fake(:first))
    assert_receive {:building, build1, :first}, 5_000

    generate = request(slug, {:generate, self(), :generate, :fake, :fake, :fake})
    wait_queued(slug, 1)
    plain = request(slug, fake(:plain))
    wait_queued(slug, 2)

    send(build1, {:finish, {:error, %{step: "first"}}})
    Task.await(first)

    assert_receive {:building, build2, :generate}, 5_000
    send(build2, {:finish, {:error, %{step: "generated"}}})
    assert Task.await(generate) == {:error, %{step: "generated"}}
    assert Task.await(plain) == {:error, %{step: "generated"}}
  end

  @tag :capture_log
  test "a crashed build answers its callers, and the next build still runs" do
    slug = slug()
    a = request(slug, fake(:a))
    assert_receive {:building, build1, :a}, 5_000
    b = request(slug, fake(:b))
    wait_queued(slug, 1)

    send(build1, :crash)
    assert {:error, %{step: "build", output: "Build crashed" <> _}} = Task.await(a)

    assert_receive {:building, build2, :b}, 5_000
    send(build2, {:finish, {:error, %{step: "b"}}})
    assert Task.await(b) == {:error, %{step: "b"}}
  end
end
