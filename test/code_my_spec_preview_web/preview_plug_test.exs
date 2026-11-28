defmodule CodeMySpecPreviewWeb.PreviewPlugTest do
  use CodeMySpecPreviewWeb.ConnCase, async: true

  alias CodeMySpecPreview.Store
  alias CodeMySpecPreviewWeb.PreviewPlug

  @moduletag :tmp_dir

  defp publish(slug, dir) do
    write = fn name, body ->
      path = Path.join(dir, name)
      File.write!(path, body)
      Store.put_file!(path)
    end

    files = %{
      "/assets/js/app.js" => write.("app.js", "console.log('plain')"),
      "/assets/js/app.js.br" => write.("app.js.br", "brotli bytes")
    }

    Store.publish!(slug, files, [
      %{"path" => "/local/hello", "view" => "HelloLocal"},
      %{"path" => "/local/posts/:id", "view" => "PostLocal"}
    ])
  end

  defp on(conn, slug), do: %{conn | host: slug <> ".localhost"}

  describe "routing" do
    test "slug/1 accepts only one valid label under the preview domain" do
      assert PreviewPlug.slug("demo.localhost") == "demo"
      assert PreviewPlug.slug("localhost") == nil
      assert PreviewPlug.slug("a.b.localhost") == nil
      assert PreviewPlug.slug("Demo.localhost") == nil
    end

    test "route_match?/2 handles params and globs" do
      assert PreviewPlug.route_match?("/local/posts/:id", "/local/posts/7")
      refute PreviewPlug.route_match?("/local/posts/:id", "/local/posts")
      assert PreviewPlug.route_match?("/local/*rest", "/local/a/b")
      refute PreviewPlug.route_match?("/local/hello", "/local/hello/x")
    end
  end

  describe "serving a release" do
    setup %{tmp_dir: dir} do
      slug = "t#{System.unique_integer([:positive])}"
      publish(slug, dir)
      %{slug: slug}
    end

    test "a live_local route gets the shell, cross-origin isolated", %{conn: conn, slug: slug} do
      conn = conn |> on(slug) |> get("/local/posts/42")

      assert html_response(conn, 200) =~ ~s(data-pop-view="PostLocal")
      assert get_resp_header(conn, "cross-origin-opener-policy") == ["same-origin"]
      assert get_resp_header(conn, "cross-origin-embedder-policy") == ["require-corp"]
      assert get_resp_header(conn, "cross-origin-resource-policy") == ["cross-origin"]
    end

    test "files are sent pre-compressed when accepted, with an etag", %{conn: conn, slug: slug} do
      br =
        conn
        |> on(slug)
        |> put_req_header("accept-encoding", "gzip, br")
        |> get("/assets/js/app.js")

      assert br.resp_body == "brotli bytes"
      assert get_resp_header(br, "content-encoding") == ["br"]

      plain = build_conn() |> on(slug) |> get("/assets/js/app.js")
      assert plain.resp_body == "console.log('plain')"
      assert [etag] = get_resp_header(plain, "etag")

      cached =
        build_conn()
        |> on(slug)
        |> put_req_header("if-none-match", etag)
        |> get("/assets/js/app.js")

      assert cached.status == 304
    end

    test "the root opens the first browser page when the app has no local /", %{
      conn: conn,
      slug: slug
    } do
      conn = conn |> on(slug) |> get("/")
      assert redirected_to(conn, 302) == "/local/hello"
      assert build_conn() |> on(slug) |> get("/local/hello") |> html_response(200)
    end

    test "a local / is served, not redirected", %{conn: conn} do
      slug = "root-#{System.unique_integer([:positive])}"
      Store.publish!(slug, %{}, [%{"path" => "/", "view" => "HomeLocal"}])
      assert conn |> on(slug) |> get("/") |> html_response(200) =~ "HomeLocal"
    end

    test "a path that needs the app's server lists the preview pages", %{conn: conn, slug: slug} do
      body = conn |> on(slug) |> get("/users") |> html_response(404)
      assert body =~ ~s(href="/local/hello")
      refute body =~ "/local/posts/:id"
    end
  end

  test "an app with no build yet is a 404", %{conn: conn} do
    assert conn |> on("never-built") |> get("/") |> html_response(404) =~ "No build yet"
  end

  test "the server's own host is not a preview", %{conn: conn} do
    conn = get(conn, "/health")
    assert response(conn, 200) == "ok"
    assert get_resp_header(conn, "cross-origin-embedder-policy") == []
  end
end
