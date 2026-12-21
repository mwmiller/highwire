defmodule HighWireWeb.DashboardTheme do
  @moduledoc """
  The Phoenix dashboard, painted with HighWire's tokens.

  LiveDashboard serves its own stylesheet from a fixed, cached path, so the
  app cannot replace it. This hook is mounted on every dashboard page and
  adds a stylesheet after the dashboard's own — which is what lets our
  colours win at equal specificity — plus the reader's stored theme and
  typography, applied before first paint the way the app's root layout does.

  The dashboard offers two pages, Metrics and HighWire, so the rules below
  cover the chrome they share and the marks they draw. The tokens carry the
  same names and values as `assets/css/app.css`; a colour changed there
  belongs here too.
  """

  use Phoenix.Component

  alias Phoenix.LiveDashboard.PageBuilder

  @doc false
  def on_mount(:theme, params, _session, socket) do
    socket = PageBuilder.register_before_closing_head_tag(socket, &head/1)

    if params["page"] in [nil, "home"] do
      # The framework's home page reports the VM. This dashboard opens on
      # the install instead.
      {:halt, Phoenix.LiveView.push_navigate(socket, to: "/dashboard/highwire")}
    else
      {:cont, socket}
    end
  end

  @doc false
  def head(assigns) do
    ~H"""
    <link rel="icon" type="image/png" sizes="32x32" href="/images/favicon-32.png" />
    <link rel="icon" href="/favicon.ico" />
    <script>
      // The dashboard is a separate document, so it reads the stored
      // preferences itself rather than inheriting them. Same keys, same
      // before-first-paint timing as the app's root layout.
      (function () {
        var root = document.documentElement
        document.title = "HighWire dashboard"
        try {
          var mode = localStorage.getItem("theme") || "dark"
          root.dataset.theme =
            mode === "system"
              ? window.matchMedia("(prefers-color-scheme: light)").matches
                ? "light"
                : "dark"
              : mode

          // Keeps the server-side placeholder SVGs on the same theme.
          document.cookie =
            "theme=" + root.dataset.theme + "; path=/; max-age=31536000; SameSite=Lax"

          var fontSize = localStorage.getItem("font-size")
          if (fontSize) root.style.fontSize = fontSize

          var fontFamily = localStorage.getItem("font-family")
          if (fontFamily) root.style.fontFamily = fontFamily
        } catch (e) {
          root.dataset.theme = "dark"
        }
      })()
    </script>
    <style>
      :root,
      html[data-theme="dark"] {
        color-scheme: dark;
        --bg-app: #0e1013;
        --bg-panel: #15171b;
        --bg-input: #212429;
        --bg-active: #2d313a;
        --border: #282c34;
        --border-soft: #1e2129;
        --border-focus: #707684;
        --text: #d7dae1;
        --text-strong: #ffffff;
        --text-dim: #8f93a0;
        --text-faint: #858a97;
        --accent: #5a9bd4;
        --ok-text: #34d399;
        --warn-text: #fbbf24;
        --bad-text: #f87171;
      }

      html[data-theme="light"] {
        color-scheme: light;
        --bg-app: #f4f4f5;
        --bg-panel: #ffffff;
        --bg-input: #ffffff;
        --bg-active: #e4e4e7;
        --border: #d4d4d8;
        --border-soft: #e4e4e7;
        --border-focus: #8d8d8d;
        --text: #27272a;
        --text-strong: #09090b;
        --text-dim: #65656e;
        --text-faint: #6d6d76;
        --accent: #2563eb;
        --ok-text: #047857;
        --warn-text: #b45309;
        --bad-text: #b91c1c;
      }

      /* The dashboard paints a blue page background (a root colour and a body
         gradient) and names its bundled font on the body. The app's colours,
         flat app surface and font stack replace all three here. */
      html {
        background-color: var(--bg-app);
        font-family: ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont,
          "Segoe UI", Roboto, "Helvetica Neue", Arial, "Noto Sans", sans-serif,
          "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji";
      }

      body {
        background-color: var(--bg-app);
        background-image: none;
        color: var(--text);
        font-family: inherit;
      }

      a {
        color: var(--accent);
      }

      header {
        background-color: var(--bg-panel);
        border-bottom: 1px solid var(--border);
      }

      /* The dashboard's heading names the framework. LiveView re-sends it on
         navigation, so the name is drawn on the menu itself: a static label
         the stylesheet owns, with nothing to rewrite after a patch. */
      #menu h1 {
        display: none;
      }

      #menu::before {
        color: var(--text-dim);
        content: "HighWire";
        font-size: 0.75rem;
        font-weight: 600;
        letter-spacing: 0.08em;
        margin-top: 0.5rem;
        text-transform: uppercase;
      }

      /* The dashboard has one node, and lists framework pages a reader of
         the app does not need. The pages stay routed; the menu leaves them
         out. */
      #nav-dropdowns #node-selection,
      footer,
      #menu-bar .menu-item-disabled,
      #menu-bar .menu-item[href$="/home"],
      #menu-bar .menu-item[href$="/memory_allocators"],
      #menu-bar .menu-item[href$="/applications"],
      #menu-bar .menu-item[href$="/processes"],
      #menu-bar .menu-item[href$="/ports"],
      #menu-bar .menu-item[href$="/sockets"],
      #menu-bar .menu-item[href$="/ets"] {
        display: none;
      }

      /* Scoped to the header so these outrank the dashboard's own rules for
         the same controls. */
      #nav-dropdowns label {
        color: var(--text-dim);
        font-size: 0.8rem;
      }

      #menu-bar {
        background-color: var(--bg-panel);
        border: 1px solid var(--border);
        box-shadow: none;
      }

      #menu-bar .menu-item {
        color: var(--text-dim);
        border-radius: 6px;
      }

      #menu-bar .menu-item:hover {
        color: var(--text-strong);
      }

      #menu-bar .menu-item.active {
        background-color: var(--bg-active);
        color: var(--text-strong);
        text-shadow: none;
      }

      #nav-dropdowns .custom-select {
        background-color: var(--bg-input);
        border: 1px solid var(--border);
        color: var(--text);
      }

      #nav-dropdowns .custom-select:focus {
        border-color: var(--border-focus);
      }

      /* The Metrics page groups its charts by nav, and the whole app reports
         under one nav, so the tab bar would hold a single tab naming that
         group. A one-item bar says nothing the charts do not; leave it out
         until there is a second group to choose from. */
      .nav-pills:has(> .nav-item:only-child) {
        display: none;
      }

      .card {
        background-color: var(--bg-panel);
        border: 1px solid var(--border);
        box-shadow: none;
      }

      /* The HighWire reporting page's own marks. Each figure sits on a
         hairline, so a column reads as one report rather than a pile of
         cards. */
      .hw-lede {
        color: var(--text-dim);
        font-size: 0.85rem;
        margin: 0 0 1.5rem;
        max-width: 44rem;
      }

      .hw-card {
        height: 100%;
      }

      .hw-card-title {
        color: var(--text-dim);
        font-size: 0.7rem;
        font-weight: 600;
        letter-spacing: 0.08em;
        margin-bottom: 0.75rem;
        text-transform: uppercase;
      }

      .hw-stat {
        align-items: baseline;
        border-bottom: 1px solid var(--border-soft);
        display: flex;
        font-size: 0.85rem;
        gap: 1rem;
        justify-content: space-between;
        padding: 0.45rem 0;
      }

      .hw-stat:last-child {
        border-bottom: 0;
        padding-bottom: 0;
      }

      .hw-stat-label {
        color: var(--text-dim);
      }

      .hw-stat-value {
        color: var(--text-strong);
        font-variant-numeric: tabular-nums;
        text-align: right;
      }

      .hw-stat-value.is-ok {
        color: var(--ok-text);
      }

      .hw-stat-value.is-warn {
        color: var(--warn-text);
      }

      .hw-stat-value.is-bad {
        color: var(--bad-text);
      }

      .hw-stat-value.is-dim {
        color: var(--text-faint);
      }
    </style>
    """
  end
end
