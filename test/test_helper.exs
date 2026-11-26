ExUnit.start()

# Playwright is only there where its browsers are installed; a LiveView journey needs none.
try do
  _ = PhoenixTest.Playwright.Supervisor.start_link()
  :ok
rescue
  _ -> :ok
end

Application.put_env(:phoenix_test, :base_url, CodeMySpecPreviewWeb.Endpoint.url())
