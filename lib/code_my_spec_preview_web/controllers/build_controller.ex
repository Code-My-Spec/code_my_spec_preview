defmodule CodeMySpecPreviewWeb.BuildController do
  @moduledoc """
  `POST /api/apps/:slug/builds`: CodeMySpec's `build` tool. Blocks until a
  build that includes this request finishes.

  Authenticated with the shared secret (`Authorization: Bearer <secret>`).

  Body: `{"repo_url": "...", "token": "..."}`, where the URL must start with
  one of the configured `:allowed_repo_prefixes` and the token can read it.
  Where path sources are allowed (development, tests), `{"path": "..."}`.
  Either may add `"sync_url"`, one of the configured sync platforms, for the
  app's data to sync through that one (`generate` takes it too).

  200: `{"ok": true, "preview_url", "build_ms", "warnings", "release_id"}`.
  422: `{"ok": false, "step", "compiler_output"}`.

  `POST /api/apps/:slug/generate`: called once when a project is created.
  Body: `{"app", "module", "repo_url", "token"}`, the token able to write the
  repo, and optionally `"stack"`: `"phoenix"` (also when absent) or `"ash"`.
  If `main` has no `mix.exs`, generates the app (`mix cms.new` for Phoenix,
  `mix cms_ash.new` for Ash) and pushes it to `main`, then builds as above,
  with `"generated": true|false` in the 200 answer. A 422 `step` may also be
  `"generate"` or `"push"`.

  `DELETE /api/apps/:slug`: stops the app's builds (anyone waiting on one
  gets 422 with step `"deleted"`) and removes its checkout and releases, so
  its preview answers "No build yet". 204, also for an app it never had.
  """
  use CodeMySpecPreviewWeb, :controller

  alias CodeMySpecPreview.{Builds, Config}

  plug :authenticate

  def create(conn, %{"slug" => slug} = params) do
    with true <- Builds.valid_slug?(slug) || {:bad, "slug must be one lowercase DNS label"},
         {:ok, source} <- source(params),
         {:ok, source} <- synced(params, source) do
      answer(conn, Builds.build(slug, source), %{})
    else
      {:bad, message} -> bad(conn, message)
    end
  end

  def generate(conn, %{"slug" => slug} = params) do
    with true <- Builds.valid_slug?(slug) || {:bad, "slug must be one lowercase DNS label"},
         true <-
           matches?(params["app"], ~r/\A[a-z][a-z0-9_]*\z/) || {:bad, "app must be snake_case"},
         true <-
           matches?(params["module"], ~r/\A[A-Z][A-Za-z0-9]*\z/) ||
             {:bad, "module must be CamelCase"},
         {:ok, stack} <- stack(params["stack"]),
         {:ok, {:git, url, token}} <- git_source(params),
         {:ok, source} <-
           synced(params, {:generate, url, token, params["app"], params["module"], stack}) do
      case Builds.build(slug, source) do
        {:ok, result} -> answer(conn, {:ok, result}, %{generated: result.generated})
        error -> answer(conn, error, %{})
      end
    else
      {:bad, message} -> bad(conn, message)
    end
  end

  def delete(conn, %{"slug" => slug}) do
    if Builds.valid_slug?(slug) do
      :ok = Builds.delete(slug)
      send_resp(conn, 204, "")
    else
      bad(conn, "slug must be one lowercase DNS label")
    end
  end

  defp matches?(value, regex), do: is_binary(value) and Regex.match?(regex, value)

  # Which generator makes the app. A request that names none is a Phoenix one.
  defp stack(nil), do: {:ok, :phoenix}
  defp stack("phoenix"), do: {:ok, :phoenix}
  defp stack("ash"), do: {:ok, :ash}
  defp stack(_), do: {:bad, "stack must be phoenix or ash"}

  defp answer(conn, {:ok, result}, extra) do
    json(
      conn,
      Map.merge(
        %{
          ok: true,
          preview_url: result.preview_url,
          build_ms: result.build_ms,
          warnings: result.warnings,
          release_id: result.release["id"]
        },
        extra
      )
    )
  end

  defp answer(conn, {:error, %{step: step, output: output}}, _extra) do
    conn
    |> put_status(422)
    |> json(%{ok: false, step: step, compiler_output: output})
  end

  defp bad(conn, message), do: conn |> put_status(400) |> json(%{ok: false, error: message})

  # A request may name the sync platform its app uses, from those configured.
  defp synced(%{"sync_url" => url}, source) when is_binary(url) do
    if url in Config.sync_urls(),
      do: {:ok, {:synced, url, source}},
      else: {:bad, "sync_url is not a configured sync platform"}
  end

  defp synced(_params, source), do: {:ok, source}

  defp source(%{"repo_url" => _, "token" => _} = params), do: git_source(params)

  defp source(%{"path" => path}) when is_binary(path) do
    if Config.get(:allow_path_sources),
      do: {:ok, {:path, path}},
      else: {:bad, "path sources are disabled on this server"}
  end

  defp source(_), do: {:bad, "send repo_url and token"}

  defp git_source(%{"repo_url" => url, "token" => token})
       when is_binary(url) and is_binary(token) do
    if Enum.any?(Config.get(:allowed_repo_prefixes), &String.starts_with?(url, &1)) and
         not String.contains?(url, ["..", "@", "?", "#"]),
       do: {:ok, {:git, url, token}},
       else: {:bad, "repo_url is not an allowed repository"}
  end

  defp git_source(_), do: {:bad, "send repo_url and token"}

  defp authenticate(conn, _opts) do
    secret = Application.fetch_env!(:code_my_spec_preview, :api_secret)

    with ["Bearer " <> given] <- get_req_header(conn, "authorization"),
         true <- is_binary(secret) and Plug.Crypto.secure_compare(given, secret) do
      conn
    else
      _ -> conn |> put_status(401) |> json(%{ok: false, error: "unauthorized"}) |> halt()
    end
  end
end
