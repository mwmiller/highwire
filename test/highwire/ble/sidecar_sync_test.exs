defmodule HighWire.Ble.SidecarSyncTest do
  use ExUnit.Case, async: false

  alias HighWire.Ble
  import HighWire.Ble.TestHelpers, only: [stop_server: 1, wait_until: 2]

  defmodule FakeSidecar do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts, name: HighWire.SSB.Sidecar)
    end

    def update(pid, opts), do: GenServer.call(pid, {:update, opts})

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call(:engine_node, _from, state), do: {:reply, state.node, state}
    def handle_call(:port, _from, state), do: {:reply, state.port, state}

    def handle_call({:update, opts}, _from, state),
      do: {:reply, :ok, Map.merge(state, Map.new(opts))}
  end

  defmodule QuietAdapter do
    @behaviour HighWire.Ble.Adapter

    use GenServer

    @impl true
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def scan(_pid), do: :ok
    @impl true
    def advertise(_pid, _advert), do: :ok
    @impl true
    def connect(_pid, _key, _timeout, _attempt), do: {:error, :not_found}
    @impl true
    def disconnect(_pid, _link), do: :ok
    @impl true
    def send_data(_pid, _link, _data), do: :ok

    @impl true
    def init(_opts), do: {:ok, %{}}
  end

  test "follows the sidecar engine node and port across restarts" do
    sidecar_a = start_sidecar!(nil, 9001)
    ble = start_ble!()

    wait_until(500, fn -> not :sys.get_state(ble).outbound end)

    :ok = FakeSidecar.update(sidecar_a, node: :"engine_a@127.0.0.1", port: 9001)

    wait_until(500, fn ->
      state = :sys.get_state(ble)

      state.engine_node == :"engine_a@127.0.0.1" and state.engine_port == 9001 and
        state.outbound
    end)

    :ok = GenServer.stop(sidecar_a)

    wait_until(500, fn ->
      state = :sys.get_state(ble)
      state.engine_node == nil and not state.outbound
    end)

    sidecar_b = start_sidecar!(:"engine_b@127.0.0.1", 9002)

    wait_until(500, fn ->
      state = :sys.get_state(ble)

      state.engine_node == :"engine_b@127.0.0.1" and state.engine_port == 9002 and
        state.outbound
    end)

    on_exit(fn -> stop_server(sidecar_b) end)
  end

  defp start_sidecar!(node, port) do
    {:ok, pid} = FakeSidecar.start_link(node: node, port: port)
    on_exit(fn -> stop_server(pid) end)
    pid
  end

  defp start_ble! do
    {:ok, ble} =
      Ble.start_link(
        adapter: QuietAdapter,
        public_key: <<0>>,
        known_keys: [],
        engine_sync_ms: 20
      )

    on_exit(fn -> stop_server(ble) end)
    ble
  end
end
