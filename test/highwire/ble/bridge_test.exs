defmodule HighWire.Ble.BridgeTest do
  @moduledoc """
  Two real erlbutt nodes replicate through the BLE bridge.

  One engine is the sidecar's own; the other is a second release node
  started for the test. Both `HighWire.Ble` instances share an in-memory
  radio. The lower public key dials: it opens a loopback listener, links
  over the fake BLE medium, and asks its engine to dial the listener.
  The other side connects the BLE link to its own erlbutt listener. The
  Secret Handshake and EBT then run as a normal SSB connection.
  """

  use ExUnit.Case, async: false

  alias HighWire.Ble
  alias HighWire.Ble.Fake.Radio
  import HighWire.Ble.TestHelpers, only: [wait_until: 2]
  alias HighWire.BleEngineFixture, as: Fixture
  alias HighWire.SSB.{Client, Keys, Network, Sidecar}
  alias HighWire.Timeline

  @moduletag timeout: 240_000
  @engine_rel Fixture.engine_rel()

  unless File.dir?(@engine_rel) do
    @moduletag skip: "erlbutt engine not built at #{@engine_rel} — run mix engine.build"
  end

  test "two erlbutt nodes replicate through the loopback bridge" do
    bridge = start_bridge!()
    %{port_a: port_a, port_b: port_b, keys_a: keys_a, keys_b: keys_b} = bridge
    %{ble_a: ble_a, ble_b: ble_b} = bridge

    client_a = start_client!(port_a, keys_a)
    client_b = start_client!(port_b, keys_b)

    assert {:ok, %{"key" => follow_key}} =
             Client.call(
               client_b,
               ["publish"],
               [Timeline.contact_content(keys_a.id, true)],
               15_000
             )

    assert String.starts_with?(follow_key, "%")

    assert wait_until(45_000, fn ->
             has_link?(ble_a, keys_b.public) and has_link?(ble_b, keys_a.public)
           end) == :ok

    text = "ble bridge post #{System.unique_integer([:positive])}"

    assert {:ok, %{"key" => post_key}} =
             Client.call(client_a, ["publish"], [Timeline.post_content(text)], 15_000)

    assert wait_until(45_000, fn ->
             case Client.call(client_b, ["get"], [%{"id" => post_key, "private" => true}], 5_000) do
               {:ok, %{"content" => %{"text" => ^text}}} -> true
               _other -> false
             end
           end) == :ok
  end

  test "a BLE link reconnects after ble_down" do
    bridge = start_bridge!()
    %{radio: radio, ble_a: ble_a, ble_b: ble_b, keys_a: keys_a, keys_b: keys_b} = bridge

    assert wait_until(45_000, fn ->
             has_link?(ble_a, keys_b.public) and has_link?(ble_b, keys_a.public)
           end) == :ok

    {central_ble, central_id, old_pid} =
      Enum.find_value([{ble_a, :a}, {ble_b, :b}], fn {ble, id} ->
        case link_pid(ble, :central) do
          pid when is_pid(pid) -> {ble, id, pid}
          _other -> nil
        end
      end)

    link = radio_link(radio, central_id)
    assert link != nil
    :ok = Radio.disconnect(radio, central_id, link)

    assert wait_until(45_000, fn ->
             case link_pid(central_ble, :central) do
               pid when is_pid(pid) and pid != old_pid -> true
               _other -> false
             end
           end) == :ok

    assert wait_until(45_000, fn ->
             has_link?(ble_a, keys_b.public) and has_link?(ble_b, keys_a.public)
           end) == :ok
  end

  defp start_bridge! do
    root = Path.join(System.tmp_dir!(), "hw-ble-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous_ssb = Application.get_env(:highwire, :ssb)
    port_a = free_port()
    port_b = free_port()
    node_b = :"ble_b_#{System.unique_integer([:positive])}@127.0.0.1"

    on_exit(fn ->
      _ = Supervisor.terminate_child(HighWire.Supervisor, Sidecar)
      restore_ssb(previous_ssb)
      File.rm_rf(root)
    end)

    Application.put_env(
      :highwire,
      :ssb,
      Keyword.merge(previous_ssb || [],
        enabled: true,
        port: port_a,
        erlbutt_rel: @engine_rel,
        net_id: Network.id(:dev)
      )
    )

    :ok = Network.set(:dev)
    _ = File.write(Network.path(), "{peer_dialer,true}.\n", [:append])

    _sidecar = start_sidecar!()
    assert wait_until(60_000, fn -> Sidecar.status() == :ready end) == :ok
    assert wait_until(15_000, fn -> File.exists?(secret_a()) end) == :ok
    keys_a = Keys.load!(secret_a())

    # The fixture needs the VM's distribution cookie, which the sidecar
    # boot set up, so it starts after the sidecar is ready.
    engine_b = Fixture.start(root: Path.join(root, "engine_b"), port: port_b, node: node_b)
    on_exit(fn -> Fixture.stop(engine_b) end)

    assert wait_until(60_000, fn ->
             File.exists?(engine_b.secret_path) and tcp_open?(port_b) and
               Node.connect(node_b) == true
           end) == :ok

    keys_b = Keys.load!(engine_b.secret_path)

    assert wait_until(60_000, fn -> engine_ready?(node_b, keys_b.public) end) == :ok

    {:ok, radio} = Radio.start_link([])
    on_exit(fn -> if Process.alive?(radio), do: GenServer.stop(radio) end)

    ble_a = start_ble!(:a, radio, keys_a, [keys_b.public], Sidecar.engine_node(), port_a)
    ble_b = start_ble!(:b, radio, keys_b, [keys_a.public], node_b, port_b)

    %{
      root: root,
      port_a: port_a,
      port_b: port_b,
      node_b: node_b,
      keys_a: keys_a,
      keys_b: keys_b,
      radio: radio,
      ble_a: ble_a,
      ble_b: ble_b
    }
  end

  defp start_ble!(id, radio, keys, known_keys, engine_node, engine_port) do
    opts = [
      adapter: HighWire.Ble.Fake,
      adapter_opts: [radio: radio, id: id],
      public_key: keys.public,
      known_keys: known_keys,
      engine_node: engine_node,
      engine_port: engine_port,
      dial_timeout: 20_000
    ]

    spec = %{
      id: {Ble, id},
      start: {Ble, :start_link, [opts]},
      restart: :temporary
    }

    start_supervised!(spec)
  end

  defp start_client!(port, keys) do
    opts = [
      port: port,
      remote_pk: keys.public,
      net_id: Base.decode64!(Sidecar.net_id()),
      keys: keys
    ]

    spec = %{
      id: {Client, System.unique_integer([:positive])},
      start: {Client, :start_link, [opts]},
      restart: :temporary
    }

    start_supervised!(spec)
  end

  defp engine_ready?(node, raw_key) do
    :erpc.call(node, :peer_registry, :find, [raw_key], 2_000) == :miss
  catch
    _kind, _reason -> false
  end

  defp has_link?(ble, key) do
    ble
    |> Ble.status()
    |> Map.fetch!(:links)
    |> Enum.any?(&(&1.key == key))
  end

  defp link_pid(ble, role) do
    ble
    |> :sys.get_state()
    |> Map.fetch!(:links)
    |> Map.values()
    |> Enum.find_value(fn
      %{role: ^role, pid: pid} -> pid
      _other -> nil
    end)
  end

  defp radio_link(radio, id) do
    radio
    |> :sys.get_state()
    |> Map.fetch!(:links)
    |> Enum.find_value(fn
      {link, %{from: ^id}} -> link
      _other -> nil
    end)
  end

  defp start_sidecar!(attempts \\ 50) do
    case Supervisor.start_child(HighWire.Supervisor, Sidecar.child_spec([])) do
      {:ok, pid} ->
        pid

      {:error, {:already_started, _pid}} when attempts > 0 ->
        Process.sleep(100)
        start_sidecar!(attempts - 1)

      {:error, :already_present} when attempts > 0 ->
        Process.sleep(100)
        start_sidecar!(attempts - 1)

      other ->
        flunk("could not start the sidecar: #{inspect(other)}")
    end
  end

  defp secret_a, do: Path.join([HighWire.home_dir(), ".ssberl", "secret"])

  defp restore_ssb(nil), do: Application.delete_env(:highwire, :ssb)
  defp restore_ssb(previous), do: Application.put_env(:highwire, :ssb, previous)

  defp free_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  defp tcp_open?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 400) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end
end
