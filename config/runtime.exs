import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/code_my_spec_preview start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint, server: true
end

# The sync platform, in every environment, so a development server can build
# apps that sync through a deployed one.
if sync_url = System.get_env("PREVIEW_SYNC_URL") do
  config :code_my_spec_preview, :previews, sync_url: sync_url
end

# The platforms a build request may name instead ("sync_url" in its body):
# one builder serves development, UAT and production, each with its own.
if sync_urls = System.get_env("PREVIEW_SYNC_URLS") do
  config :code_my_spec_preview, :previews, sync_urls: String.split(sync_urls, ",", trim: true)
end

if config_env() == :prod do
  config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
    http: [port: String.to_integer(System.get_env("PORT", "4000"))]

  # Previews. The build dirs must have no spaces (the brotli NIF won't build).
  work_dir = System.get_env("PREVIEW_WORK_DIR", "/data/work")
  domain = System.get_env("PREVIEW_DOMAIN", "codemyspec.app")

  config :code_my_spec_preview, :previews,
    domain: domain,
    public_url: System.get_env("PREVIEW_PUBLIC_URL", "https://{slug}.codemyspec.app/"),
    work_dir: work_dir,
    store_dir: System.get_env("PREVIEW_STORE_DIR", "/data/store"),
    # "none" only where bubblewrap can't run (see CodeMySpecPreview.Sandbox).
    sandbox:
      (case System.get_env("PREVIEW_SANDBOX", "bwrap") do
         "none" ->
           :none

         "bwrap" ->
           {:bwrap, ro: String.split(System.get_env("PREVIEW_SANDBOX_RO", ""), ":", trim: true)}
       end),
    build_env: %{
      "PATH" => System.get_env("PREVIEW_BUILD_PATH", "/usr/local/bin:/usr/bin:/bin"),
      # Hex and rebar, installed read-only by the image. Each build gets its
      # own HOME (CodeMySpecPreview.Builder.home/1).
      "MIX_HOME" => System.get_env("PREVIEW_MIX_HOME", "/usr/local/lib/mix"),
      "LANG" => "C.UTF-8"
    },
    # For testing an image against a directory mounted into it.
    allow_path_sources: System.get_env("PREVIEW_ALLOW_PATH_SOURCES") == "true",
    # The image installs phoenix_browser here; every build adds it as a path dep.
    phoenix_browser: System.get_env("PREVIEW_PHOENIX_BROWSER", "/opt/phoenix_browser"),
    # The sync platform, such as "https://sync.example". Unset: no sync.
    sync_url: System.get_env("PREVIEW_SYNC_URL"),
    # The image installs cms_new here, outside /data (a volume would hide it).
    generator: [
      command: ~w(mix cms.new),
      ash_command: ~w(mix cms_ash.new),
      archives: System.get_env("PREVIEW_GENERATOR_ARCHIVES", "/opt/cms_new/archives")
    ],
    # "none" turns sharing off (see CodeMySpecPreview.Shared). A subdomain,
    # not the bare domain, so it goes through the same proxy as the previews.
    shared_url:
      (case System.get_env("PREVIEW_SHARED_URL", "https://shared.#{domain}/__shared/") do
         "none" -> nil
         url -> url
       end),
    seed: System.get_env("PREVIEW_SEED", "true") == "true",
    # See CodeMySpecPreview.Capacity. "none" turns culling off.
    max_builds: String.to_integer(System.get_env("PREVIEW_MAX_BUILDS", "3")),
    build_memory_mb: String.to_integer(System.get_env("PREVIEW_BUILD_MEMORY_MB", "2048")),
    max_disk_percent:
      (case System.get_env("PREVIEW_MAX_DISK_PERCENT", "80") do
         "none" -> nil
         percent -> String.to_integer(percent)
       end)

  config :code_my_spec_preview,
         :api_secret,
         System.get_env("PREVIEW_API_SECRET") ||
           raise("environment variable PREVIEW_API_SECRET is missing")

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :code_my_spec_preview, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :code_my_spec_preview, CodeMySpecPreviewWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
