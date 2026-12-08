defmodule CodeMySpecPreviewWeb.BuildControllerTest do
  use CodeMySpecPreviewWeb.ConnCase, async: true

  defp post_build(conn, slug, body, secret \\ "test-secret") do
    conn
    |> put_req_header("authorization", "Bearer " <> secret)
    |> post("/api/apps/#{slug}/builds", body)
  end

  test "rejects a wrong secret", %{conn: conn} do
    assert conn |> post_build("demo", %{}, "nope") |> json_response(401) == %{
             "ok" => false,
             "error" => "unauthorized"
           }
  end

  test "rejects a slug that isn't one DNS label", %{conn: conn} do
    assert conn |> post_build("Bad_Slug", %{"path" => "/x"}) |> json_response(400)
  end

  test "rejects a repository outside the allowed prefixes", %{conn: conn} do
    for url <- [
          "https://github.com/someone-else/app",
          "https://github.com/Code-My-Spec/../x",
          "https://u@github.com/Code-My-Spec/x"
        ] do
      body =
        conn |> post_build("demo", %{"repo_url" => url, "token" => "t"}) |> json_response(400)

      assert body["error"] =~ "not an allowed repository"
    end
  end

  test "rejects path sources where they are disabled", %{conn: conn} do
    body = conn |> post_build("demo", %{"path" => "/etc"}) |> json_response(400)
    assert body["error"] =~ "disabled"
  end

  test "rejects a sync platform that isn't configured", %{conn: conn} do
    body =
      conn
      |> post_build("demo", %{
        "repo_url" => "https://github.com/Code-My-Spec/app",
        "token" => "t",
        "sync_url" => "https://sync.elsewhere.example"
      })
      |> json_response(400)

    assert body["error"] =~ "not a configured sync platform"
  end
end
