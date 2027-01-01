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

  test "an engine node or port change stops the old links" do
    listener_a = listen!()
    listener_b = listen!()
    port_a = port_of(listener_a)
    port_b = port_of(listener_b)

    sidecar = start_sidecar!(:"engine_a@127.0.0.1", port_a)
    ble = start_ble!()
    wait_until(500, fn -> :sys.get_state(ble).outbound end)

    adapter_pid = :sys.get_state(ble).adapter_pid
    send(ble, {:ble_up, adapter_pid, :link_a, %{key: <<2>>, role: :peripheral}})
    wait_until(500, fn -> map_size(:sys.get_state(ble).links) == 1 end)
    link_a = :sys.get_state(ble).links |> Map.values() |> hd()
    link_a_pid = link_a.pid
    ref_a = Process.monitor(link_a.pid)

    :ok = FakeSidecar.update(sidecar, port: port_b)

    wait_until(500, fn ->
      state = :sys.get_state(ble)
      state.engine_port == port_b and state.links == %{}
    end)

    assert_receive {:DOWN, ^ref_a, :process, ^link_a_pid, _reason}, 500

    send(ble, {:ble_up, adapter_pid, :link_b, %{key: <<3>>, role: :peripheral}})
    wait_until(500, fn -> map_size(:sys.get_state(ble).links) == 1 end)
    link_b = :sys.get_state(ble).links |> Map.values() |> hd()
    link_b_pid = link_b.pid
    ref_b = Process.monitor(link_b.pid)

    :ok = FakeSidecar.update(sidecar, node: :"engine_b@127.0.0.1")

    wait_until(500, fn ->
      state = :sys.get_state(ble)
      state.engine_node == :"engine_b@127.0.0.1" and state.links == %{}
    end)

    assert_receive {:DOWN, ^ref_b, :process, ^link_b_pid, _reason}, 500
  end

  defp listen! do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    on_exit(fn -> :gen_tcp.close(listener) end)
    listener
  end

  defp port_of(listener) do
    {:ok, port} = :inet.port(listener)
    port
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
