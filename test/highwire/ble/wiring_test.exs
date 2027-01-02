defmodule HighWire.Ble.WiringTest do
  use ExUnit.Case, async: false

  alias HighWire.Ble
  import HighWire.Ble.TestHelpers, only: [wait_until: 2]
  alias HighWire.SSB.{Identities, Keys, Network, Sidecar}

  defmodule WiringAdapter do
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
    def init(opts) do
      if test = opts[:test], do: send(test, {:ble_adapter_started, self(), opts[:public_key]})
      {:ok, %{}}
    end
  end

  setup do
    tmp = Path.join(System.tmp_dir!(), "hw-ble-wiring-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    previous_home = Application.get_env(:highwire, :application_dir)
    previous_ssb = Application.get_env(:highwire, :ssb)
    previous_ble = Application.get_env(:highwire, :ble)
    Application.put_env(:highwire, :application_dir, tmp)

    on_exit(fn ->
      remove_child(Sidecar)
      remove_child(Ble)
      restore(:application_dir, previous_home)
      restore(:ssb, previous_ssb)
      restore(:ble, previous_ble)
      File.rm_rf(tmp)
    end)

    {:ok, first} = Identities.create("First")
    {:ok, second} = Identities.create("Second")

    {:ok, %{first: first, second: second}}
  end

  test "the application adds the Ble child after the sidecar when configured" do
    refute Enum.any?(HighWire.Application.children(), &(child_id(&1) == Ble))

    configured!(test: self())
    children = HighWire.Application.children()

    sidecar_index = Enum.find_index(children, &(child_id(&1) == Sidecar))
    ble_index = Enum.find_index(children, &(child_id(&1) == Ble))

    assert is_integer(sidecar_index)
    assert ble_index == sidecar_index + 1

    spec = HighWire.Application.ble_child_spec()
    assert spec.id == Ble
    assert spec.restart == :permanent
    assert spec.start == {Ble, :start_link, []}
  end

  test "the configured Ble child starts under the supervisor with the active identity" do
    configured!(test: self())

    assert Process.whereis(Ble) == nil
    assert :ok = Ble.start_child()

    pid = Process.whereis(Ble)
    assert is_pid(pid)
    assert Process.whereis(Ble) == pid

    public = Keys.id_to_public(Identities.active_id())
    assert_receive {:ble_adapter_started, _adapter, ^public}, 500
    assert :sys.get_state(pid).public_key == public

    assert :ok = Ble.start_child()
    assert Process.whereis(Ble) == pid

    assert {Ble, ^pid, :worker, _modules} =
             List.keyfind(Supervisor.which_children(HighWire.Supervisor), Ble, 0)
  end

  test "a sidecar restart restarts the Ble child" do
    configured!(test: self())

    assert :ok = Sidecar.restart()
    wait_until(1_000, fn -> is_pid(Process.whereis(Ble)) end)

    first_ble = Process.whereis(Ble)
    first_ref = Process.monitor(first_ble)
    public = Keys.id_to_public(Identities.active_id())
    assert_receive {:ble_adapter_started, _adapter, ^public}, 500

    assert :ok = Sidecar.restart()

    wait_until(1_000, fn -> is_pid(Process.whereis(Ble)) and Process.whereis(Ble) != first_ble end)

    assert_receive {:DOWN, ^first_ref, :process, ^first_ble, _reason}, 500
    assert_receive {:ble_adapter_started, _adapter, ^public}, 500
    assert is_pid(Process.whereis(Sidecar))
  end

  test "turning the switch on and off starts and stops the Ble child" do
    configured!(test: self())

    Application.put_env(
      :highwire,
      :ble,
      Keyword.put(Application.get_env(:highwire, :ble), :enabled, false)
    )

    refute Ble.enabled?()
    assert Process.whereis(Ble) == nil

    assert :ok = Ble.set_enabled(true)
    assert Ble.enabled?()
    assert is_pid(Process.whereis(Ble))
    public = Keys.id_to_public(Identities.active_id())
    assert_receive {:ble_adapter_started, _adapter, ^public}, 500

    assert :ok = Ble.set_enabled(false)
    refute Ble.enabled?()
    refute Process.whereis(Ble)
  end

  test "a saved setting overrides the config default" do
    previous = Application.get_env(:highwire, :ble)

    on_exit(fn ->
      HighWire.Ble.Settings.clear()

      if previous,
        do: Application.put_env(:highwire, :ble, previous),
        else: Application.delete_env(:highwire, :ble)
    end)

    Application.put_env(:highwire, :ble, enabled: false)
    refute Ble.enabled?()

    HighWire.Ble.Settings.put_enabled(true)
    assert Ble.enabled?()

    Application.put_env(:highwire, :ble, enabled: true)
    HighWire.Ble.Settings.put_enabled(false)
    refute Ble.enabled?()
  end

  test "an identity switch restarts the Ble child with the new public key", %{second: second} do
    configured!(test: self())

    assert :ok = Sidecar.restart()
    wait_until(1_000, fn -> is_pid(Process.whereis(Ble)) end)

    first_ble = Process.whereis(Ble)
    first_ref = Process.monitor(first_ble)
    first_public = Keys.id_to_public(Identities.active_id())
    assert_receive {:ble_adapter_started, _adapter, ^first_public}, 500

    assert :ok = Sidecar.switch_identity(second)

    wait_until(1_000, fn -> is_pid(Process.whereis(Ble)) and Process.whereis(Ble) != first_ble end)

    second_public = Keys.id_to_public(second)
    assert_receive {:DOWN, ^first_ref, :process, ^first_ble, _reason}, 500
    assert_receive {:ble_adapter_started, _adapter, ^second_public}, 500
    assert :sys.get_state(Process.whereis(Ble)).public_key == second_public
  end

  defp configured!(adapter_opts) do
    ssb = Application.get_env(:highwire, :ssb, [])

    Application.put_env(
      :highwire,
      :ssb,
      Keyword.merge(ssb,
        enabled: true,
        port: free_port(),
        erlbutt_rel: Path.join(HighWire.home_dir(), "missing-engine"),
        net_id: Network.id(:dev)
      )
    )

    Application.put_env(:highwire, :ble,
      enabled: true,
      adapter: WiringAdapter,
      adapter_opts: adapter_opts,
      engine_sync_ms: 20
    )

    :ok = Network.set(:dev)
  end

  defp child_id(%{id: id}), do: id
  defp child_id({id, _opts}), do: id
  defp child_id(id), do: id

  defp remove_child(id) do
    _ = Supervisor.terminate_child(HighWire.Supervisor, id)
    _ = Supervisor.delete_child(HighWire.Supervisor, id)
    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:highwire, key)
  defp restore(key, previous), do: Application.put_env(:highwire, key, previous)

  defp free_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end
end
