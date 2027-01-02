# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# Use the `tz` IANA time zone database for DateTime timezone handling

# The first-run welcome page: a fresh identity is greeted once with the
# pub invite form. Tests turn the offer off, as they do the contact
# drain: a test that boots the sidecar on the shared test home would
# otherwise leave a marker behind that redirects every later page. The
# welcome page's own tests turn it back on.
config :highwire, :first_run, enabled: Mix.env() != :test

# Configures the endpoint
config :highwire, HighWireWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: HighWireWeb.ErrorHTML, json: HighWireWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: HighWire.PubSub,
  http: [ip: {127, 0, 0, 1}, port: 0],
  server: true,
  live_view: [signing_salt: "7c42r28o"]

config :tailwind,
  version: "3.4.19",
  default: [
    args: ~w(
    --config=tailwind.config.js
    --input=css/app.css
    --output=../priv/static/assets/app.css
  ),
    cd: Path.expand("../assets", __DIR__)
  ]

# Configure esbuild (the version is required).
config :esbuild,
  version: "0.28.2",
  default: [
    args: ~w(js/app.js --bundle --target=es2016 --outdir=../priv/static/assets),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

# Configures Elixir's Logger
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Render memoization. The Eviction strategy bounds the cache by the
# memory it occupies: once the cached ETS tables exceed max_threshold
# bytes, the least-recently-read entries are dropped down to
# min_threshold. Thresholds are bytes, not entry counts — Markdown
# bodies vary wildly in size, so bytes track the real cost. Entries
# also expire 31 minutes after they are cached, so a stale blob
# revision never outlives a restart's working set by much.
config :memoize,
  cache_strategy: Memoize.CacheStrategy.Eviction

config :memoize, Memoize.CacheStrategy.Eviction,
  min_threshold: 6_000_000,
  max_threshold: 8_000_000

# The BLE transport. It is off by default and needs an adapter module
# and an enabled sidecar. `adapter` names the module that implements
# HighWire.Ble.Adapter; `adapter_opts` passes extra options to it. On
# macOS, use HighWire.Ble.MacOS (build the helper with
# scripts/build-ble-macos.sh).
config :highwire, :ble,
  enabled: false,
  adapter: nil

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
