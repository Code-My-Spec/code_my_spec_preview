# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :code_my_spec_preview,
  generators: [timestamp_type: :utc_datetime]

# Configure the endpoint
config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: CodeMySpecPreviewWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: CodeMySpecPreview.PubSub,
  live_view: [signing_salt: "0xjnTD1L"]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Previews: see CodeMySpecPreview.Config. Production overrides these in
# runtime.exs.
config :code_my_spec_preview, :previews,
  domain: "localhost",
  public_url: "http://{slug}.localhost:4100/",
  work_dir: "/tmp/cms_preview/work",
  store_dir: "/tmp/cms_preview/store",
  timeout_ms: 60_000,
  cold_timeout_ms: 900_000,
  max_output_bytes: 30_000_000,
  sandbox: :none,
  build_env: %{
    "PATH" => System.get_env("PATH", "/usr/bin:/bin"),
    # Each build gets its own HOME; Hex and rebar come from here.
    "MIX_HOME" => System.get_env("MIX_HOME", Path.expand("~/.mix")),
    "LANG" => "C.UTF-8"
  },
  # The organisation customer repos are made in, and the one they were made in
  # before it.
  allowed_repo_prefixes: [
    "https://github.com/code-my-spec-customer-repos/",
    "https://github.com/Code-My-Spec/"
  ],
  allow_path_sources: false,
  phoenix_browser:
    System.get_env("PREVIEW_PHOENIX_BROWSER", Path.expand("../phoenix_browser", __DIR__)),
  generator: [command: ~w(mix cms.new), ash_command: ~w(mix cms_ash.new), archives: nil],
  shared_url: "http://localhost:4100/__shared/",
  seed: false,
  max_builds: 3,
  build_memory_mb: 2048,
  max_disk_percent: nil

# The shared secret CodeMySpec sends to the build API. Set in runtime.exs.
config :code_my_spec_preview, :api_secret, nil

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
