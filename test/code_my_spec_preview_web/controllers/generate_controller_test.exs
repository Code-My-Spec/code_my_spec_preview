defmodule CodeMySpecPreviewWeb.GenerateControllerTest do
  use CodeMySpecPreviewWeb.ConnCase, async: true

  # Repos are local bare repos (file://, allowed in test config) and the
  # generator is test/support/fake_cms_new.sh, whose mix.exs fails, so a
  # generate answers 422 at deps.get once the push is done.

  @repos Path.join(System.tmp_dir!(), "cms_preview_test/repos")

  defp post_generate(conn, slug, body, secret \\ "test-secret") do
    conn
    |> put_req_header("authorization", "Bearer " <> secret)
    |> post("/api/apps/#{slug}/generate", body)
  end

  defp body(url, overrides \\ %{}) do
    Map.merge(
      %{"app" => "my_app", "module" => "MyApp", "repo_url" => url, "token" => "secret-token"},
      overrides
    )
  end

  defp git!(args, cd) do
    {out, 0} =
      System.cmd(
        "git",
        ~w(-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false) ++ args,
        cd: cd,
        stderr_to_stdout: true
      )

    out
  end

  # A bare repo whose main holds `files`, like the one CodeMySpec creates.
  defp repo!(files) do
    name = "repo-#{System.unique_integer([:positive])}"
    bare = Path.join(@repos, name <> ".git")
    seed = Path.join(@repos, name <> "-seed")
    File.rm_rf!(bare)
    File.rm_rf!(seed)
    File.mkdir_p!(bare)
    git!(~w(init -q --bare --initial-branch=main), bare)
    git!(["clone", "-q", bare, seed], @repos)
    git!(~w(checkout -q -b main), seed)

    for {path, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(seed, path)))
      File.write!(Path.join(seed, path), content)
    end

    git!(~w(add -A), seed)
    git!(~w(commit -q -m init), seed)
    git!(~w(push -q origin main), seed)
    File.rm_rf!(seed)
    on_exit(fn -> File.rm_rf!(bare) end)
    {"file://" <> bare, bare}
  end

  defp slug, do: "gen-#{System.unique_integer([:positive])}"

  test "rejects a wrong secret", %{conn: conn} do
    assert conn |> post_generate("demo", %{}, "nope") |> json_response(401) == %{
             "ok" => false,
             "error" => "unauthorized"
           }
  end

  test "rejects a bad slug, app, module or repository", %{conn: conn} do
    url = "https://github.com/Code-My-Spec/app"

    for {slug, body, error} <- [
          {"Bad_Slug", body(url), "slug"},
          {"demo", body(url, %{"app" => "MyApp"}), "app"},
          {"demo", body(url, %{"app" => "my-app"}), "app"},
          {"demo", Map.delete(body(url), "app"), "app"},
          {"demo", body(url, %{"module" => "my_app"}), "module"},
          {"demo", body(url, %{"module" => "My.App"}), "module"},
          {"demo", body("https://github.com/someone-else/app"), "not an allowed repository"},
          {"demo", body("https://u@github.com/Code-My-Spec/x"), "not an allowed repository"},
          {"demo", Map.delete(body(url), "token"), "repo_url and token"},
          {"demo", body(url, %{"stack" => "rust"}), "stack"}
        ] do
      assert conn |> post_generate(slug, body) |> json_response(400) |> Map.fetch!("error") =~
               error
    end
  end

  test "does not take a path source", %{conn: conn} do
    body = %{"app" => "my_app", "module" => "MyApp", "path" => "/etc"}
    assert conn |> post_generate("demo", body) |> json_response(400)
  end

  test "skips generating when main already has a mix.exs", %{conn: conn} do
    mix = """
    defmodule Existing.MixProject do
      use Mix.Project
      def project, do: raise("existing app")
      defp deps, do: []
    end
    """

    {url, bare} = repo!(%{"mix.exs" => mix})

    body = conn |> post_generate(slug(), body(url)) |> json_response(422)

    assert body["step"] == "deps.get"
    assert body["compiler_output"] =~ "existing app"
    assert git!(~w(log --format=%s main), bare) == "init\n"
  end

  test "generates, commits and pushes the app, keeping main's files", %{conn: conn} do
    {url, bare} = repo!(%{".github/workflows/ci.yml" => "main ci\n"})

    body = conn |> post_generate(slug(), body(url)) |> json_response(422)

    # The build ran on the pushed app (the fake app's mix.exs raises).
    assert body["step"] == "deps.get"
    assert body["compiler_output"] =~ "fake app"
    refute body["compiler_output"] =~ "secret-token"

    assert git!(["log", "--format=%an <%ae> %s", "main"], bare) ==
             "CodeMySpec <bot@codemyspec.com> Generate the app\nTest <test@example.com> init\n"

    assert git!(~w(show main:.github/workflows/ci.yml), bare) == "main ci\n"
    assert git!(~w(show main:lib/my_app.ex), bare) == "generated\n"
    refute git!(~w(ls-tree -r --name-only main), bare) =~ ".git/marker"
    # Locked before the push: the app's image build copies mix.lock.
    assert git!(~w(show main:mix.lock), bare) == "locked\n"
  end

  test "an Ash stack generates with the Ash generator; phoenix or none with cms.new",
       %{conn: conn} do
    for {stack, generated} <- [{"ash", "generated ash\n"}, {"phoenix", "generated\n"}] do
      {url, bare} = repo!(%{".github/workflows/ci.yml" => "main ci\n"})

      conn
      |> post_generate(slug(), body(url, %{"stack" => stack}))
      |> json_response(422)

      assert git!(~w(show main:lib/my_app.ex), bare) == generated
    end
  end

  test "rebases onto a main that moved during the generate", %{conn: conn} do
    {url, bare} = repo!(%{".github/workflows/ci.yml" => "main ci\n"})

    body = conn |> post_generate(slug(), body(url, %{"app" => "racy"})) |> json_response(422)

    assert body["step"] == "deps.get"

    assert git!(~w(log --format=%s main), bare) ==
             "Generate the app\nAgent README\ninit\n"

    # The agent's README wins the add/add conflict; the app is all there.
    assert git!(~w(show main:README.md), bare) == "agent readme\n"
    assert git!(~w(show main:lib/racy.ex), bare) == "generated\n"
    assert git!(~w(show main:.github/workflows/ci.yml), bare) == "main ci\n"
  end

  test "a second generate builds without generating again", %{conn: conn} do
    {url, bare} = repo!(%{".github/workflows/ci.yml" => "main ci\n"})
    slug = slug()

    post_generate(conn, slug, body(url)) |> json_response(422)
    post_generate(build_conn(), slug, body(url)) |> json_response(422)

    assert git!(~w(rev-list --count main), bare) == "2\n"
  end

  test "a failing generator answers step generate and pushes nothing", %{conn: conn} do
    {url, bare} = repo!(%{".github/workflows/ci.yml" => "main ci\n"})

    body = conn |> post_generate(slug(), body(url, %{"app" => "broken"})) |> json_response(422)

    assert body["step"] == "generate"
    assert body["compiler_output"] =~ "generator failed"
    assert git!(~w(rev-list --count main), bare) == "1\n"
  end

  test "the checkout keeps no credentials", %{conn: conn} do
    {url, _bare} = repo!(%{".github/workflows/ci.yml" => "main ci\n"})
    slug = slug()

    post_generate(conn, slug, body(url)) |> json_response(422)

    src = Path.join([CodeMySpecPreview.Config.get(:work_dir), "apps", slug, "src"])

    for file <- Path.wildcard(Path.join(src, "**"), match_dot: true), File.regular?(file) do
      contents = File.read!(file)
      refute contents =~ "secret-token", file
      refute contents =~ Base.encode64("x-access-token:secret-token"), file
    end
  end
end
