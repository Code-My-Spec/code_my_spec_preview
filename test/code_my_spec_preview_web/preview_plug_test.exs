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
      "/assets/js/app.js.br" => write.("app.js.br", "brotli bytes"),
      "/index.html" =>
        write.("index.html", "<html><head><title>Host</title></head><body></body></html>")
    }

    Store.publish!(slug, files, [])
  end

  defp on(conn, slug), do: %{conn | host: slug <> ".localhost"}

  describe "routing" do
    test "slug/1 accepts only one valid label under the preview domain" do
      assert PreviewPlug.slug("demo.localhost") == "demo"
      assert PreviewPlug.slug("localhost") == nil
      assert PreviewPlug.slug("a.b.localhost") == nil
      assert PreviewPlug.slug("Demo.localhost") == nil
    end
  end

  describe "serving a release" do
    setup %{tmp_dir: dir} do
      slug = "t#{System.unique_integer([:positive])}"
      publish(slug, dir)
      %{slug: slug}
    end

    test "any other path gets the host page, cross-origin isolated", %{conn: conn, slug: slug} do
      conn = conn |> on(slug) |> get("/todos/42/edit")

      html = html_response(conn, 200)
      assert html =~ "<title>Host</title>"
      assert html =~ ~s(<script defer src="/__preview/preview.js"></script></head>)
      assert html =~ ~s(name="preview-release")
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

    test "the root gets the host page too", %{conn: conn, slug: slug} do
      assert conn |> on(slug) |> get("/") |> html_response(200) =~ "<title>Host</title>"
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

  describe "shared files" do
    test "are served on any host, immutable and readable cross-origin", %{
      conn: conn,
      tmp_dir: dir
    } do
      path = Path.join(dir, "beam.wasm")
      File.write!(path, "wasm bytes")
      hash = Store.put_file!(path)
      File.write!(path <> ".br", "brotli wasm")
      Store.put_encoded!(hash, "br", path <> ".br")

      conn = get(conn, "/__shared/#{hash}/beam.wasm")

      assert response(conn, 200) == "wasm bytes"
      assert get_resp_header(conn, "content-type") == ["application/wasm"]
      assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert get_resp_header(conn, "cross-origin-resource-policy") == ["cross-origin"]

      conn =
        build_conn()
        |> put_req_header("accept-encoding", "gzip, br")
        |> Map.put(:host, "demo.localhost")
        |> get("/__shared/#{hash}/beam.wasm")

      assert response(conn, 200) == "brotli wasm"
      assert get_resp_header(conn, "content-encoding") == ["br"]
    end

    test "an unknown hash is a 404", %{conn: conn} do
      conn = get(conn, "/__shared/#{String.duplicate("a", 64)}/beam.wasm")
      assert response(conn, 404)
    end
  end

  describe "hot_swap/2" do
    # Release files as a template-only edit changes them: the app bundle
    # (renamed with its hash) and Popcorn's manifest, which names it.
    @old_app "/__popcorn/otp/lib/app.#{String.duplicate("a", 64)}.tar"
    @new_app "/__popcorn/otp/lib/app.#{String.duplicate("b", 64)}.tar"
    @base %{
      "/index.html" => "h1",
      "/__popcorn/beam.wasm" => "h2",
      "/__popcorn/beam.wasm.br" => "h3"
    }

    defp release(app, manifest),
      do:
        Map.merge(@base, %{
          app => "app",
          (app <> ".br") => "app-br",
          "/__popcorn/otp/manifest.json" => manifest
        })

    test "a build that changed only the app bundle swaps in the new bundle" do
      assert PreviewPlug.hot_swap(release(@old_app, "m1"), release(@new_app, "m2")) == @new_app
    end

    test "a change to anything else reloads" do
      new = release(@new_app, "m2") |> Map.put("/__popcorn/beam.wasm.br", "h4")
      assert PreviewPlug.hot_swap(release(@old_app, "m1"), new) == nil
    end

    test "a build that didn't change the app bundle reloads" do
      assert PreviewPlug.hot_swap(release(@old_app, "m1"), release(@old_app, "m1")) == nil
    end
  end
end
