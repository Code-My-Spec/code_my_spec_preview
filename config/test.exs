import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
  # Each run of the suite is handed a port of its own, so two do not collide.
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PHX_TEST_PORT") || "4002")],
  secret_key_base: "4+8AqNdp3pNyT2gzwhPXdGjFbp/Spnd0XiKSJx+0Z0nSFrXdv7c7va7T49rd2UDV",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Journey tests. `just demo` sets CMS_JOURNEY_VIDEO_DIR; with it, Playwright records video.
config :phoenix_test, otp_app: :code_my_spec_preview, endpoint: CodeMySpecPreviewWeb.Endpoint

config :phoenix_test,
  playwright: [
    browser_context_opts:
      if(dir = System.get_env("CMS_JOURNEY_VIDEO_DIR"), do: [record_video: %{dir: dir}], else: [])
  ]

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Previews: a fresh store per run; builds aren't run by the suite.
config :code_my_spec_preview, :previews,
  work_dir: Path.join(System.tmp_dir!(), "cms_preview_test/work"),
  store_dir: Path.join(System.tmp_dir!(), "cms_preview_test/store_#{System.os_time()}")

config :code_my_spec_preview, :api_secret, "test-secret"
