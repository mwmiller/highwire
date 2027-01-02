defmodule HighWireWeb.SettingsLive do
  @moduledoc """
  Application settings — Patchwork's settings page, packaged for the
  browser: colour scheme, font size, font family, the opt-in
  "Participating" tab, spellchecking, and the version line.

  Appearance preferences are client-side: the value lives in
  `localStorage` and is applied to `<html>` by the `Prefs` hook the
  moment a control changes, with the root-layout script reapplying it
  before first paint on the next load. The server only renders the
  controls; aria-pressed and checkbox checked states mark the active
  choice in the DOM, so they survive LiveView patches.

  Network concerns — the profile switcher and the dialer controls —
  live on the Network page (`/network`), not here.
  """

  use HighWireWeb, :live_view

  alias HighWire.Ble
  alias HighWireWeb.Components.{Nav, Shell}

  @modes ["system", "light", "dark"]

  @font_sizes [
    {"", "Default"},
    {"8px", "8px"},
    {"10px", "10px"},
    {"12px", "12px"},
    {"14px", "14px"},
    {"16px", "16px"},
    {"18px", "18px"},
    {"20px", "20px"}
  ]

  @font_families [
    {"", "Default"},
    {"serif", "Serif"},
    {"sans-serif", "Sans"},
    {"cursive", "Cursive"},
    {"fantasy", "Fantasy"},
    {"monospace", "Monospace"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Settings",
       modes: @modes,
       font_sizes: @font_sizes,
       font_families: @font_families,
       version: HighWire.version(),
       ble_enabled: Ble.enabled?(),
       ble_available: not is_nil(Ble.adapter())
     )}
  end

  @impl true
  def handle_event("ble-toggle", params, socket) do
    enabled = params["ble"] == "on"
    _ = Ble.set_enabled(enabled)
    {:noreply, assign(socket, ble_enabled: Ble.enabled?())}
  end

  # Nothing should message this page, but a live view that matches only
  # its own messages dies on anything else; a settings page must not be
  # the thing that falls over.
  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Shell.app gossip={@gossip}>
      <:rail>
        <Nav.rail_label>On this page</Nav.rail_label>
        <Nav.rail_link href="#appearance">Appearance</Nav.rail_link>
        <Nav.rail_link href="#notifications">Notification options</Nav.rail_link>
        <Nav.rail_link href="#writing">Writing</Nav.rail_link>
        <Nav.rail_link href="#bluetooth">Bluetooth</Nav.rail_link>
        <Nav.rail_link href="#information">Information</Nav.rail_link>
      </:rail>

      <section class="flex-1 overflow-y-auto">
        <div class="mx-auto max-w-2xl px-6 py-10">
          <h1 class="text-xl font-bold text-paper">Settings</h1>

          <div phx-hook="Prefs" id="prefs">
            <h2
              id="appearance"
              class="mt-6 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
            >
              Appearance
            </h2>

            <p class="mt-3 text-sm text-dim">
              Colour scheme for HighWire. The choice is stored in this browser;
              "system" follows your operating system's light/dark preference.
            </p>

            <div class="mt-4 flex flex-wrap gap-3" role="group" aria-label="Colour scheme">
              <button
                :for={mode <- @modes}
                type="button"
                class="pref-choice"
                data-pref-key="theme"
                data-pref-value={mode}
                aria-pressed="false"
              >
                {String.capitalize(mode)}
              </button>
            </div>

            <p class="mt-6 text-sm text-dim">
              Base text size for the whole interface.
            </p>

            <div class="mt-3 flex flex-wrap gap-3" role="group" aria-label="Font size">
              <button
                :for={{value, label} <- @font_sizes}
                type="button"
                class="pref-choice"
                data-pref-key="font-size"
                data-pref-value={value}
                aria-pressed="false"
              >
                {label}
              </button>
            </div>

            <p class="mt-6 text-sm text-dim">
              Typeface for the whole interface, as in Patchwork.
            </p>

            <div class="mt-3 flex flex-wrap gap-3" role="group" aria-label="Font family">
              <button
                :for={{value, label} <- @font_families}
                type="button"
                class="pref-choice"
                data-pref-key="font-family"
                data-pref-value={value}
                aria-pressed="false"
              >
                {label}
              </button>
            </div>

            <h2
              id="notifications"
              class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
            >
              Notification options
            </h2>

            <label class="mt-3 flex items-start gap-2 text-sm text-dim">
              <input
                type="checkbox"
                data-pref-key="participating"
                data-pref-on="on"
                data-pref-off="off"
                class="mt-0.5 h-4 w-4 rounded border-edge accent-accent"
              /> Include "Participating" tab in the navigation bar
            </label>

            <h2
              id="writing"
              class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
            >
              Writing
            </h2>

            <label class="mt-3 flex items-start gap-2 text-sm text-dim">
              <input
                type="checkbox"
                data-pref-key="spellcheck"
                data-pref-on="on"
                data-pref-off="off"
                class="mt-0.5 h-4 w-4 rounded border-edge accent-accent"
              /> Enable spellchecking in text fields
            </label>

            <h2
              id="bluetooth"
              class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
            >
              Bluetooth
            </h2>

            <p class="mt-3 text-sm text-dim">
              Connect to nearby peers over Bluetooth when the internet is not available.
            </p>

            <form id="ble-form" phx-change="ble-toggle" class="mt-3">
              <label class="flex items-start gap-2 text-sm text-dim">
                <input
                  type="checkbox"
                  name="ble"
                  value="on"
                  checked={@ble_enabled}
                  disabled={not @ble_available}
                  class="mt-0.5 h-4 w-4 rounded border-edge accent-accent"
                /> Use Bluetooth transport
              </label>
            </form>

            <p :if={not @ble_available} id="ble-unavailable" class="mt-2 text-xs text-dim">
              No Bluetooth adapter is available in this build.
            </p>

            <h2
              id="information"
              class="mt-8 border-b border-edge pb-2 text-sm font-semibold uppercase tracking-wide text-sub"
            >
              Information
            </h2>

            <p class="mt-3 text-sm text-dim">HighWire {@version} · MIT</p>

            <.link
              navigate="/diagnostics"
              class="mt-3 inline-block text-sm text-accent underline-offset-2 hover:underline"
            >
              Diagnostics →
            </.link>
          </div>
        </div>
      </section>
    </Shell.app>
    """
  end
end
