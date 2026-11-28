defmodule CodeMySpecPreviewWeb.DeleteControllerTest do
  use CodeMySpecPreviewWeb.ConnCase, async: true

  alias CodeMySpecPreview.{Config, Store}

  @repos Path.join(System.tmp_dir!(), "cms_preview_test/repos")

  defp delete_app(conn, slug, secret \\ "test-secret") do
    conn
    |> put_req_header("authorization", "Bearer " <> secret)
    |> delete("/api/apps/#{slug}")
  end

  defp slug, do: "del-#{System.unique_integer([:positive])}"

  test "rejects a wrong secret and a bad slug", %{conn: conn} do
    assert conn |> delete_app("demo", "nope") |> json_response(401)
    assert build_conn() |> delete_app("Bad_Slug") |> json_response(400)
  end

  test "an unknown app answers 204", %{conn: conn} do
    assert conn |> delete_app(slug()) |> response(204)
  end

  test "removes the app's release and checkout", %{conn: conn} do
    slug = slug()
    Store.publish!(slug, %{}, [])
    src = Path.join([Config.get(:work_dir), "apps", slug, "src"])
    File.mkdir_p!(src)

    assert conn |> delete_app(slug) |> response(204)
    assert Store.current(slug) == nil
    refute File.exists?(Path.dirname(src))
    assert build_conn() |> get("http://#{slug}.localhost/") |> response(404) =~ "No build yet"
  end

  test "stops a running build and answers its caller", %{conn: _conn} do
    {url, _bare} = repo!()
    slug = slug()
    pid_file = Path.join([Config.get(:work_dir), "apps", slug, "generate", "slow.pid"])

    caller =
      Task.async(fn ->
        build_conn()
        |> put_req_header("authorization", "Bearer test-secret")
        |> post("/api/apps/#{slug}/generate", %{
          "app" => "slow",
          "module" => "Slow",
          "repo_url" => url,
          "token" => "t"
        })
        |> json_response(422)
      end)

    os_pid = wait_for(pid_file)
    assert build_conn() |> delete_app(slug) |> response(204)

    assert Task.await(caller)["step"] == "deleted"
    assert wait_until(fn -> not running?(os_pid) end)
    refute File.exists?(Path.join([Config.get(:work_dir), "apps", slug]))
  end

  defp running?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))

  defp wait_for(file) do
    true = wait_until(fn -> File.exists?(file) and File.read!(file) != "" end)
    file |> File.read!() |> String.trim()
  end

  # Polls an outside process (a file, an OS pid), which can't be awaited.
  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> receive(after: (50 -> wait_until(fun, tries - 1)))
    end
  end

  defp repo!() do
    name = "repo-#{System.unique_integer([:positive])}"
    bare = Path.join(@repos, name <> ".git")
    seed = Path.join(@repos, name <> "-seed")
    File.mkdir_p!(bare)
    git = &System.cmd("git", ~w(-c user.name=T -c user.email=t@example.com) ++ &1, cd: &2)
    git.(~w(init -q --bare --initial-branch=main), bare)
    git.(["clone", "-q", bare, seed], @repos)
    git.(~w(checkout -q -b main), seed)
    File.write!(Path.join(seed, "README.md"), "hi\n")
    git.(~w(add -A), seed)
    git.(~w(commit -q -m init), seed)
    git.(~w(push -q origin main), seed)
    File.rm_rf!(seed)
    on_exit(fn -> File.rm_rf!(bare) end)
    {"file://" <> bare, bare}
  end
end
