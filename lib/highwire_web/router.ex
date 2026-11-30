defmodule HighWireWeb.Router do
  use HighWireWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, {HighWireWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", HighWireWeb do
    pipe_through :browser

    # The gate: with a first-run import waiting, every app route halts
    # into /import at mount. /import itself lives outside the session —
    # a hook must not redirect its own page.
    live_session :app,
      on_mount: [
        {HighWireWeb.Hooks, :import_gate},
        {HighWireWeb.Hooks, :first_run},
        {HighWireWeb.Hooks, :gossip}
      ] do
      live("/", TimelineLive)
      live("/about", Live)
      live("/profile", ProfileLive)
      live("/network", NetworkLive)
      live("/games", GamesLive)
      live("/games/:game_id", GameLive)
      live("/identity", IdentityLive)
      live("/settings", SettingsLive)
      live("/diagnostics", DiagnosticsLive)
      live("/post/:key", PostLive)
      live("/blobs", BlobsLive)
    end

    live("/import", ImportLive)

    # The first-run page, outside the gated session for the same reason:
    # the hook that sends a new identity here must not bounce it back.
    live("/welcome", WelcomeLive)

    # Attaching an image *writes* to the engine's blob store, so unlike
    # the read-only blob GETs below this one runs in the browser pipeline:
    # that is what makes the layout's csrf-token meta the price of a POST,
    # and what keeps a page on some other origin from filling the store.
    post "/blob", BlobController, :create
  end

  # Blobs are static bytes: no session, CSRF or format negotiation.
  scope "/", HighWireWeb do
    get "/blob/:key", BlobController, :show
    get "/identicon/:key", BlobController, :ident
  end

  # Other scopes may use custom stacks.
  # scope "/api", HighWireWeb do
  #   pipe_through :api
  # end

  import Phoenix.LiveDashboard.Router

  scope "/" do
    pipe_through :browser

    live_dashboard "/dashboard",
      metrics: HighWireWeb.Telemetry,
      on_mount: [{HighWireWeb.DashboardTheme, :theme}],
      additional_pages: [highwire: HighWireWeb.DashboardLive],
      request_logger: false
  end
end
