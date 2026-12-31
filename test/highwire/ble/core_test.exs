defmodule HighWire.Ble.CoreTest do
  use ExUnit.Case, async: true

  alias HighWire.Ble
  import HighWire.Ble.TestHelpers, only: [socket_pair: 0, stop_server: 1, wait_until: 2]

  defmodule StubAdapter do
    @behaviour HighWire.Ble.Adapter

    use GenServer

    @impl true
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def scan(pid), do: GenServer.call(pid, :scan)
    @impl true
    def advertise(pid, _advert), do: GenServer.call(pid, :advertise)
    @impl true
    def connect(pid, key, _timeout, _attempt), do: GenServer.call(pid, {:connect, key})
    @impl true
    def disconnect(pid, link), do: GenServer.call(pid, {:disconnect, link})
    @impl true
    def send_data(_pid, _link, _data), do: :ok

    @impl true
    def init(opts) do
      state = %{
        owner: Keyword.fetch!(opts, :owner),
        test: Keyword.fetch!(opts, :test),
        keys: Keyword.get(opts, :discover_keys, []),
        remaining_failures: Keyword.get(opts, :fail_connects, 0)
      }

      send(state.test, {:stub_adapter, self()})
      {:ok, state}
    end

    @impl true
    def handle_call(:scan, _from, state) do
      Enum.each(state.keys, fn key ->
        send(state.owner, {:ble_discovered, self(), %{key: key}})
      end)

      {:reply, :ok, state}
    end

    def handle_call(:advertise, _from, state), do: {:reply, :ok, state}

    def handle_call({:connect, key}, _from, state) do
      now = System.monotonic_time(:millisecond)
      send(state.test, {:connect_attempt, key})
      send(state.test, {:connect_time, key, now})

      if state.remaining_failures > 0 do
        {:reply, {:error, :not_found},
         %{state | remaining_failures: state.remaining_failures - 1}}
      else
        {:reply, :ok, state}
      end
    end

    def handle_call({:disconnect, link}, _from, state) do
      send(state.test, {:adapter_disconnect, link})
      {:reply, :ok, state}
    end
  end

  test "enabled? follows the :ble config" do
    previous = Application.get_env(:highwire, :ble)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:highwire, :ble, previous),
        else: Application.delete_env(:highwire, :ble)
    end)

    Application.put_env(:highwire, :ble, enabled: false)
    refute Ble.enabled?()

    Application.put_env(:highwire, :ble, enabled: true)
    assert Ble.enabled?()
  end

  test "a failed dial backs off and is retried" do
    ble = start_ble!(adapter_opts: [test: self(), discover_keys: [<<1>>], fail_connects: 1])

    assert_receive {:connect_attempt, <<1>>}, 500
    assert Ble.status(ble).pending == []

    assert_receive {:connect_attempt, <<1>>}, 500
    assert Ble.status(ble).pending == [<<1>>]

    refute_receive {:connect_attempt, <<1>>}, 150
  end

  test "a pending dial times out and backs off" do
    ble = start_ble!(connect_timeout: 60, dial_timeout: 5_000)

    assert_receive {:connect_attempt, <<1>>}, 500
    assert Ble.status(ble).pending == [<<1>>]

    wait_until(500, fn -> Ble.status(ble).pending == [] end)
    assert_receive {:connect_attempt, <<1>>}, 500
  end

  test "each skipped key waits its own retry delay" do
    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 2_000,
        retry_max_ms: 2_000,
        adapter_opts: [test: self(), discover_keys: [<<1>>]],
        known_keys: [<<1>>, <<2>>]
      )

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500
    assert_receive {:connect_time, <<1>>, _t1_initial}, 500
    skip_attempt(ble, <<1>>)

    Process.sleep(300)
    send(ble, {:ble_discovered, adapter_pid, %{key: <<2>>}})
    assert_receive {:connect_attempt, <<2>>}, 500
    assert_receive {:connect_time, <<2>>, t2_initial}, 500
    skip_attempt(ble, <<2>>)

    assert_receive {:connect_attempt, <<1>>}, 3_000
    assert_receive {:connect_attempt, <<2>>}, 3_000
    assert_receive {:connect_time, <<2>>, t2_retry}, 500

    assert t2_retry - t2_initial >= 1_500
  end

  test "a failed dial with a zero retry base does not recurse without end" do
    test = self()

    listen = fn _port, _opts ->
      send(test, :listen_failed)
      {:error, :eaddrinuse}
    end

    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 0,
        retry_max_ms: 0,
        listen: listen
      )

    assert_receive :listen_failed, 500
    assert Process.alive?(ble)
    assert Ble.status(ble).pending == []
  end

  test "a synchronous connect error frees the dial slot for the next key" do
    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 5_000,
        retry_max_ms: 5_000,
        max_dials: 1,
        adapter_opts: [test: self(), discover_keys: [<<1>>, <<2>>], fail_connects: 1],
        known_keys: [<<1>>, <<2>>]
      )

    assert_receive {:connect_attempt, <<1>>}, 500
    assert_receive {:connect_attempt, <<2>>}, 500
    assert Ble.status(ble).pending == [<<2>>]
  end

  test "a listen failure with a zero retry base does not recurse while another key is inflight" do
    test = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    listen = fn port, opts ->
      n = Agent.get_and_update(counter, fn n -> {n, n + 1} end)

      if n == 1 do
        send(test, :listen_failed)
        {:error, :eaddrinuse}
      else
        :gen_tcp.listen(port, opts)
      end
    end

    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 0,
        retry_max_ms: 0,
        adapter_opts: [test: self(), discover_keys: [<<1>>, <<2>>]],
        known_keys: [<<1>>, <<2>>],
        listen: listen
      )

    assert_receive :listen_failed, 500
    assert Process.alive?(ble)

    wait_until(500, fn -> Enum.sort(Ble.status(ble).pending) == [<<1>>, <<2>>] end)
  end

  test "a failed loopback listen schedules a retry" do
    test = self()

    listen = fn _port, _opts ->
      send(test, :listen_failed)
      {:error, :eaddrinuse}
    end

    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 60,
        retry_max_ms: 120,
        listen: listen
      )

    assert_receive :listen_failed, 500
    assert Ble.status(ble).pending == []
    assert_receive :listen_failed, 500
  end

  test "a late connect timeout does not fail a live pending dial" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000)

    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    :sys.replace_state(ble, fn state ->
      pending = Map.fetch!(state.pending, <<1>>)
      put_in(state, [:pending, <<1>>], %{pending | ble_link: :ble_link})
    end)

    send(ble, {:connect_timeout, <<1>>, attempt})
    assert Ble.status(ble).pending == [<<1>>]

    send(ble, {:pending_timeout, <<1>>, attempt})
    assert Ble.status(ble).pending == []
  end

  test "a late dial result with a stale attempt reference is ignored" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000)

    assert_receive {:connect_attempt, <<1>>}, 500
    assert Ble.status(ble).pending == [<<1>>]

    send(ble, {:ble_dial_result, make_ref(), <<1>>, {:ok, self()}})
    send(ble, {:ble_dial_result, make_ref(), <<1>>, {:error, :timeout}})

    assert Ble.status(ble).pending == [<<1>>]
    refute_receive {:connect_attempt, <<1>>}, 100
  end

  test "an already connected peer is skipped and tried again later" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000, retry_base_ms: 80)

    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    send(ble, {:ble_dial_result, attempt, <<1>>, {:error, :already_connected}})
    assert Ble.status(ble).pending == []

    assert_receive {:connect_attempt, <<1>>}, 500
  end

  test "a failed socket handoff clears the pending dial and disconnects once" do
    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 5_000,
        retry_max_ms: 5_000
      )

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500
    assert Ble.status(ble).pending == [<<1>>]

    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)
    socket = socket_owned_by(self())
    send(ble, {:ble_accepted, <<1>>, attempt, socket})

    send(
      ble,
      {:ble_up, adapter_pid, :ble_link, %{key: <<1>>, role: :central, attempt: attempt}}
    )

    assert Ble.status(ble).pending == []
    assert_receive {:adapter_disconnect, :ble_link}, 500
    refute_receive {:adapter_disconnect, :ble_link}, 100
    refute_receive {:connect_attempt, <<1>>}, 100
  end

  test "a real link start failure clears the pending dial and disconnects once" do
    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        retry_base_ms: 5_000,
        retry_max_ms: 5_000,
        link_start: fn _opts -> {:error, :boom} end
      )

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500
    assert Ble.status(ble).pending == [<<1>>]

    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)
    socket = socket_owned_by(ble)
    send(ble, {:ble_accepted, <<1>>, attempt, socket})

    send(
      ble,
      {:ble_up, adapter_pid, :ble_link, %{key: <<1>>, role: :central, attempt: attempt}}
    )

    assert Ble.status(ble).pending == []
    assert_receive {:adapter_disconnect, :ble_link}, 500
    refute_receive {:adapter_disconnect, :ble_link}, 100
    refute_receive {:connect_attempt, <<1>>}, 100
  end

  test "a peripheral link does not mark a pending dial as linked" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)

    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000, engine_port: port)

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500

    send(ble, {:ble_up, adapter_pid, :other_link, %{key: <<1>>, role: :peripheral}})

    wait_until(500, fn -> map_size(:sys.get_state(ble).links) == 1 end)
    %{linked: linked} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)
    refute linked
  end

  test "a failed peripheral link start disconnects the BLE link" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)

    ble =
      start_ble!(
        connect_timeout: 5_000,
        dial_timeout: 5_000,
        engine_port: port,
        link_start: fn _opts -> {:error, :boom} end
      )

    assert_receive {:stub_adapter, adapter_pid}, 500

    send(ble, {:ble_up, adapter_pid, :inbound_link, %{key: <<2>>, role: :peripheral}})

    assert_receive {:adapter_disconnect, :inbound_link}, 500
    refute_receive {:adapter_disconnect, :inbound_link}, 100
    assert Ble.status(ble).links == []
  end

  test "a late ble_failed with a stale attempt does not fail a newer pending dial" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000, retry_base_ms: 60)

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: first} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    send(ble, {:connect_timeout, <<1>>, first})
    assert Ble.status(ble).pending == []

    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: second} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)
    assert second != first

    send(ble, {:ble_failed, adapter_pid, <<1>>, :timeout, first})
    assert :sys.get_state(ble).pending |> Map.fetch!(<<1>>) |> Map.fetch!(:attempt) == second
    refute_receive {:connect_attempt, <<1>>}, 150
  end

  test "a late ble_up with a stale attempt is ignored and disconnected" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000, retry_base_ms: 60)

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: first} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    send(ble, {:connect_timeout, <<1>>, first})
    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: second} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    send(
      ble,
      {:ble_up, adapter_pid, :old_link, %{key: <<1>>, role: :central, attempt: first}}
    )

    assert_receive {:adapter_disconnect, :old_link}, 500

    %{attempt: attempt, ble_link: ble_link} =
      :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    assert attempt == second
    assert ble_link == nil
  end

  test "a late ble_accepted with a stale attempt is ignored and the socket is closed" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000)

    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: first} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    socket = socket_owned_by(ble)
    assert :erlang.port_info(socket) != :undefined

    send(ble, {:ble_accepted, <<1>>, make_ref(), socket})

    wait_until(500, fn -> :erlang.port_info(socket) == :undefined end)
    %{attempt: attempt, sock: sock} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)
    assert attempt == first
    assert sock == nil
  end

  test "a second ble_accepted for the same attempt closes the new socket" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000)

    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    first = socket_owned_by(ble)
    second = socket_owned_by(ble)

    send(ble, {:ble_accepted, <<1>>, attempt, first})

    wait_until(500, fn ->
      :sys.get_state(ble).pending |> Map.fetch!(<<1>>) |> Map.fetch!(:sock) == first
    end)

    send(ble, {:ble_accepted, <<1>>, attempt, second})

    wait_until(500, fn -> :erlang.port_info(second) == :undefined end)
    %{sock: sock} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)
    assert sock == first
    assert :erlang.port_info(first) != :undefined
  end

  test "a duplicate central ble_up for the same attempt is ignored" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000)

    assert_receive {:stub_adapter, adapter_pid}, 500
    assert_receive {:connect_attempt, <<1>>}, 500

    :sys.replace_state(ble, fn state ->
      pending = Map.fetch!(state.pending, <<1>>)
      put_in(state, [:pending, <<1>>], %{pending | ble_link: :ble_link})
    end)

    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    send(
      ble,
      {:ble_up, adapter_pid, :ble_link, %{key: <<1>>, role: :central, attempt: attempt}}
    )

    refute_receive {:adapter_disconnect, :ble_link}, 100

    %{attempt: kept_attempt, ble_link: kept_link} =
      :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    assert kept_attempt == attempt
    assert kept_link == :ble_link
  end

  test "a shutdown signal runs terminate and stops the adapter" do
    test = self()

    opts = [
      adapter: StubAdapter,
      adapter_opts: [test: test],
      public_key: <<0>>,
      known_keys: [],
      engine_node: :"ble_core_test@127.0.0.1",
      connect_timeout: 5_000,
      dial_timeout: 5_000
    ]

    spec = %{id: Ble, start: {Ble, :start_link, [opts]}}

    {:ok, sup} = Supervisor.start_link([spec], strategy: :one_for_one)
    on_exit(fn -> stop_server(sup) end)

    assert_receive {:stub_adapter, adapter_pid}, 500
    [{_, ble, _, _}] = Supervisor.which_children(sup)

    ref = Process.monitor(ble)
    adapter_ref = Process.monitor(adapter_pid)

    :ok = Supervisor.terminate_child(sup, Ble)

    assert_receive {:DOWN, ^ref, :process, ^ble, :shutdown}, 500
    assert_receive {:DOWN, ^adapter_ref, :process, ^adapter_pid, _reason}, 500
  end

  test "an old skip timer cannot clear a newer skip early" do
    ble = start_ble!(connect_timeout: 5_000, dial_timeout: 5_000, retry_base_ms: 5_000)

    assert_receive {:connect_attempt, <<1>>}, 500
    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(<<1>>)

    old_ref = make_ref()
    old_timer = Process.send_after(ble, {:expire_skip, <<1>>, old_ref}, 100)

    :sys.replace_state(ble, fn state ->
      put_in(state, [:skipped, <<1>>], %{timer: old_timer, ref: old_ref})
    end)

    send(ble, {:ble_dial_result, attempt, <<1>>, {:error, :already_connected}})
    assert Ble.status(ble).pending == []

    assert %{ref: ref} = :sys.get_state(ble).skipped[<<1>>]
    assert ref != old_ref

    send(ble, {:expire_skip, <<1>>, old_ref})
    assert Map.has_key?(:sys.get_state(ble).skipped, <<1>>)
  end

  defp skip_attempt(ble, key) do
    %{attempt: attempt} = :sys.get_state(ble).pending |> Map.fetch!(key)
    send(ble, {:ble_dial_result, attempt, key, {:error, :already_connected}})
    assert Ble.status(ble).pending == []
  end

  defp start_ble!(opts) do
    {:ok, ble} =
      Ble.start_link(
        Keyword.merge(
          [
            adapter: StubAdapter,
            adapter_opts: [test: self(), discover_keys: [<<1>>]],
            public_key: <<0>>,
            known_keys: [<<1>>],
            engine_node: :"ble_core_test@127.0.0.1",
            retry_base_ms: 60,
            retry_max_ms: 120,
            dial_timeout: 1_000
          ],
          opts
        )
      )

    on_exit(fn -> stop_server(ble) end)
    ble
  end

  defp socket_owned_by(owner) do
    {server, client} = socket_pair()
    :gen_tcp.close(client)
    :ok = :gen_tcp.controlling_process(server, owner)
    server
  end
end
