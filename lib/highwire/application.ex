defmodule HighWire.Application do
  @moduledoc false

  use Application

  alias HighWire.Ble
  alias HighWire.SSB.Sidecar

  @impl true
  def start(_type, _args) do
    File.mkdir_p!(HighWire.images_dir())

    opts = [strategy: :one_for_one, name: HighWire.Supervisor]
    Supervisor.start_link(children(), opts)
  end

  @doc false
  def children do
    [
      HighWireWeb.Telemetry,
      {Phoenix.PubSub, name: HighWire.PubSub},
      {Task.Supervisor, name: HighWire.TaskSupervisor}
    ] ++
      sidecar_children() ++
      ble_children() ++
      [HighWire.SSB.SecondWriter] ++
      [HighWire.Drafts] ++
      [
        HighWire.Suggester,
        HighWire.SSB.MessageIndex,
        HighWire.ThreadGraph,
        HighWire.TimelineCache,
        HighWire.Games.Catalog,
        HighWire.Backgammon.Store,
        HighWire.Chess.Store,
        HighWire.Chess.Legacy.Store,
        HighWire.Chess.Kibitz,
        HighWire.Contacts,
        HighWire.SSB.Profile,
        HighWire.SSB.Relations,
        HighWire.ContactCache,
        HighWire.Timeline,
        HighWire.BlobAccess,
        HighWireWeb.Endpoint,
        # The disk-heavy indexes start after the HTTP listener is up,
        # so the window and cached feed are served while they load.
        HighWire.SearchIndex,
        HighWire.BlobIndex
      ]
  end

  @doc false
  def ble_child_spec do
    %{id: Ble, start: {Ble, :start_link, []}, restart: :permanent}
  end

  defp sidecar_children do
    if Sidecar.enabled?(), do: [Sidecar], else: []
  end

  defp ble_children do
    if Ble.configured?(), do: [ble_child_spec()], else: []
  end

  @impl true
  def config_change(changed, _new, removed) do
    HighWireWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
