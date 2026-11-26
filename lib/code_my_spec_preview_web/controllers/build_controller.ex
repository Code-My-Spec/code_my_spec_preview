defmodule CodeMySpecPreviewWeb.BuildController do
  @moduledoc """
  `POST /api/apps/:slug/builds`: CodeMySpec's `build` tool. Blocks until a
  build that includes this request finishes.

  Authenticated with the shared secret (`Authorization: Bearer <secret>`).

  Body: `{"repo_url": "...", "token": "..."}`, where the URL must start with
  one of the configured `:allowed_repo_prefixes` and the token can read it.
  Where path sources are allowed (development, tests), `{"path": "..."}`.

  200: `{"ok": true, "preview_url", "build_ms", "warnings", "release_id"}`.
  422: `{"ok": false, "step", "compiler_output"}`.
  """
  use CodeMySpecPreviewWeb, :controller

  alias CodeMySpecPreview.{Builds, Config}

  plug :authenticate

  def create(conn, %{"slug" => slug} = params) do
    with true <- Builds.valid_slug?(slug) || {:bad, "slug must be one lowercase DNS label"},
         {:ok, source} <- source(params) do
      case Builds.build(slug, source) do
        {:ok, result} ->
          json(conn, %{
            ok: true,
            preview_url: result.preview_url,
            build_ms: result.build_ms,
            warnings: result.warnings,
            release_id: result.release["id"]
          })

        {:error, %{step: step, output: output}} ->
          conn
          |> put_status(422)
          |> json(%{ok: false, step: step, compiler_output: output})
      end
    else
      {:bad, message} -> conn |> put_status(400) |> json(%{ok: false, error: message})
    end
  end

  defp source(%{"repo_url" => url, "token" => token}) when is_binary(url) and is_binary(token) do
    if Enum.any?(Config.get(:allowed_repo_prefixes), &String.starts_with?(url, &1)) and
         not String.contains?(url, ["..", "@", "?", "#"]),
       do: {:ok, {:git, url, token}},
       else: {:bad, "repo_url is not an allowed repository"}
  end

  defp source(%{"path" => path}) when is_binary(path) do
    if Config.get(:allow_path_sources),
      do: {:ok, {:path, path}},
      else: {:bad, "path sources are disabled on this server"}
  end

  defp source(_), do: {:bad, "send repo_url and token"}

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
