defmodule CodeMySpecPreview.CapacityTest do
  # Capacity and the store are shared by the whole app.
  use ExUnit.Case, async: false

  alias CodeMySpecPreview.{Capacity, Store}

  defp holder(parent) do
    spawn(fn ->
      Capacity.request()

      receive do
        {Capacity, :go} -> send(parent, {:go, self()})
      end

      receive do
        :release -> Capacity.release()
      end

      receive do
        :exit -> :ok
      end
    end)
  end

  setup do
    max = Application.fetch_env!(:code_my_spec_preview, :previews)

    on_exit(fn -> Application.put_env(:code_my_spec_preview, :previews, max) end)

    Application.put_env(:code_my_spec_preview, :previews, Keyword.put(max, :max_builds, 1))
    :ok
  end

  test "a build waits for a slot, and gets it when one is released" do
    a = holder(self())
    assert_receive {:go, ^a}

    b = holder(self())
    refute_receive {:go, ^b}, 100
    assert %{running: 1, waiting: 1} = Capacity.status()

    send(a, :release)
    assert_receive {:go, ^b}
    send(b, :release)
  end

  test "a holder that exits gives its slot back" do
    a = holder(self())
    assert_receive {:go, ^a}
    b = holder(self())

    Process.exit(a, :kill)
    assert_receive {:go, ^b}
    send(b, :release)
  end

  test "with_slot runs the function and gives the slot back" do
    assert Capacity.with_slot(fn -> :done end) == :done
    assert %{running: 0, waiting: 0} = Capacity.status()
  end

  @tag :tmp_dir
  test "only the current release is kept, and garbage collection keeps what releases use",
       %{tmp_dir: dir} do
    write = fn name, body ->
      path = Path.join(dir, name)
      File.write!(path, body)
      Store.put_file!(path)
    end

    shared = write.("beam.wasm", "wasm #{System.unique_integer()}")
    js = write.("app.js", ~s[new URL("https://shared/#{shared}/beam.wasm")])
    old = write.("old.js", "old #{System.unique_integer()}")
    slug = "gc-#{System.unique_integer([:positive])}"

    Store.publish!(slug, %{"/old.js" => old}, [])
    Store.publish!(slug, %{"/app.js" => js}, [])

    releases = Path.join([CodeMySpecPreview.Config.get(:store_dir), "apps", slug, "releases"])
    assert [_] = File.ls!(releases)

    Store.collect_garbage!()

    assert File.exists?(Store.object_path(js))
    assert File.exists?(Store.object_path(shared))
    refute File.exists?(Store.object_path(old))
    Store.delete!(slug)
  end
end
