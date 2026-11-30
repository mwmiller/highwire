defmodule HighWireWeb.DashboardLive do
  @moduledoc """
  The HighWire page on the Phoenix dashboard: this install, what its
  timeline is carrying, and what its search index is doing.

  Every figure comes from the source the app itself reads — the timeline
  snapshot, the sidecar status, the index's status snapshot — so the
  dashboard reports the install rather than a second opinion about it.
  The page follows the dashboard's refresh interval like any other.
  """

  use Phoenix.LiveDashboard.PageBuilder

  alias HighWire.{SearchIndex, Timeline}
  alias HighWire.SSB.{Network, Sidecar}

  @impl true
  def menu_link(_session, _capabilities), do: {:ok, "HighWire"}

  @impl true
  def mount(_params, _session, socket), do: {:ok, refresh(socket)}

  @impl true
  def handle_refresh(socket), do: {:noreply, refresh(socket)}

  defp refresh(socket) do
    {timeline, payload} = Timeline.snapshot()
    sidecar = Sidecar.status()
    search = SearchIndex.status()

    assign(socket,
      version: HighWire.version(),
      network: Network.label(Network.current()),
      sidecar_label: sidecar_label(sidecar),
      sidecar_tone: sidecar_tone(sidecar),
      timeline_label: timeline_label(timeline),
      timeline_tone: timeline_tone(timeline),
      peers: Timeline.connection_count(),
      followed: length(payload.follows),
      blocked: length(payload.blocked),
      messages: length(payload.messages),
      threads: length(payload.feed),
      search_label: search_label(search),
      search_tone: search_tone(search),
      searches: SearchIndex.searches(),
      cap: SearchIndex.max_hits()
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <p class="hw-lede">
      This install, the timeline it reads, and the index behind search. Figures follow the refresh interval above.
    </p>

    <.row>
      <:col>
        <div class="card hw-card">
          <div class="card-body">
            <h6 class="hw-card-title">Install</h6>
            <.stat label="Version" value={@version} />
            <.stat label="Network" value={@network} />
            <.stat label="Engine" value={@sidecar_label} tone={@sidecar_tone} />
            <.stat label="Timeline" value={@timeline_label} tone={@timeline_tone} />
          </div>
        </div>
      </:col>

      <:col>
        <div class="card hw-card">
          <div class="card-body">
            <h6 class="hw-card-title">Timeline</h6>
            <.stat label="Peers" value={@peers} />
            <.stat label="Feeds followed" value={@followed} />
            <.stat label="Blocked feeds" value={@blocked} />
            <.stat label="Messages in window" value={@messages} />
            <.stat label="Threads in window" value={@threads} />
          </div>
        </div>
      </:col>

      <:col>
        <div class="card hw-card">
          <div class="card-body">
            <h6 class="hw-card-title">Search</h6>
            <.stat label="Index" value={@search_label} tone={@search_tone} />
            <.stat label="Searches since start" value={@searches} />
            <.stat label="Results kept per query" value={@cap} />
          </div>
        </div>
      </:col>
    </.row>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :tone, :string, default: nil

  def stat(assigns) do
    ~H"""
    <div class="hw-stat">
      <span class="hw-stat-label">{@label}</span>
      <span class={["hw-stat-value", @tone]}>{@value}</span>
    </div>
    """
  end

  defp sidecar_label(:ready), do: "ready"
  defp sidecar_label(:down), do: "down"
  defp sidecar_label(:disabled), do: "disabled"
  defp sidecar_label(other), do: to_string(other)

  defp sidecar_tone(:ready), do: "is-ok"
  defp sidecar_tone(:down), do: "is-bad"
  defp sidecar_tone(_), do: "is-warn"

  defp timeline_label(:ok), do: "live"
  defp timeline_label(:loading), do: "loading"
  defp timeline_label(:connecting), do: "connecting"
  defp timeline_label(:disabled), do: "disabled"
  defp timeline_label(:down), do: "down"
  defp timeline_label(other), do: to_string(other)

  defp timeline_tone(:ok), do: "is-ok"
  defp timeline_tone(:disabled), do: "is-dim"
  defp timeline_tone(:down), do: "is-bad"
  defp timeline_tone(_), do: "is-warn"

  defp search_label(:live), do: "live"
  defp search_label({:crawling, 0}), do: "crawling"
  defp search_label({:crawling, n}), do: "crawling · #{n} indexed"
  defp search_label(other), do: to_string(other)

  defp search_tone(:live), do: "is-ok"
  defp search_tone(:unavailable), do: "is-bad"
  defp search_tone(:disabled), do: "is-dim"
  defp search_tone(_), do: "is-warn"
end
