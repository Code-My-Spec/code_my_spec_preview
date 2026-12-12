import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "QK4uW2yYcbcPXC0SLVPlG5brsPlvoKdabbUQCvkqlw8c/ynWA3D5Kw/HbtoHLRkZ",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :code_my_spec_preview, :previews,
  work_dir: Path.join(System.tmp_dir!(), "cms_preview_test/work"),
  store_dir: Path.join(System.tmp_dir!(), "cms_preview_test/store_#{System.os_time()}"),
  # Generate tests push to local bare repos and use a stand-in generator.
  allowed_repo_prefixes: [
    "https://github.com/Code-My-Spec/",
    "file://" <> Path.join(System.tmp_dir!(), "cms_preview_test/repos/")
  ],
  generator: [
    command: [Path.expand("../test/support/fake_cms_new.sh", __DIR__)],
    ash_command: [
      "env",
      "FAKE_STACK=ash",
      Path.expand("../test/support/fake_cms_new.sh", __DIR__)
    ],
    # The fake app's mix.exs raises, so `mix deps.get` cannot lock it.
    lock: [Path.expand("../test/support/fake_lock.sh", __DIR__)],
    archives: nil
  ]

config :code_my_spec_preview, :api_secret, "test-secret"

# Builds of different apps start together (CodeMySpecPreview.Capacity).
config :code_my_spec_preview, :build_settle_ms, 0

# Builds.AppServer's builder: fakes sources marked :fake, else the real one.
config :code_my_spec_preview, :builder, CodeMySpecPreview.FakeBuilder
