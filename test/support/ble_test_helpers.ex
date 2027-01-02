defmodule HighWire.Ble.TestHelpers do
  @moduledoc "Small helpers shared by the BLE tests."

  @doc "Polls `fun` until it is truthy. Raises after `timeout` milliseconds."
  def wait_until(timeout, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_loop(deadline, fun, timeout)
  end

  defp wait_loop(deadline, fun, timeout) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise ExUnit.AssertionError,
          message: "wait_until timed out after #{timeout} ms"

      true ->
        Process.sleep(10)
        wait_loop(deadline, fun, timeout)
    end
  end

  @doc "Stops `pid` with `GenServer.stop/1`, ignoring a process that is already down."
  def stop_server(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal)
      catch
        :exit, _reason -> :ok
      end
    end
  end

  @doc "An open loopback TCP pair `{server, client}`, both passive and binary."
  def socket_pair do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listen)
    :gen_tcp.close(listen)
    {server, client}
  end
end

defmodule HighWire.Ble.TestAdapter do
  @moduledoc """
  A BLE adapter stub for tests.

  Options: `discover_keys:` sends those keys to the owner on `scan`;
  `fail_connects:` fails that many connects before it succeeds; `test:`
  receives `{:stub_adapter, adapter}`, `{:ble_adapter_started, adapter,
  public_key}`, `{:connect_attempt, key}`, `{:connect_time, key, now}`
  and `{:adapter_disconnect, link}` messages.
  """

  @behaviour HighWire.Ble.Adapter

  use GenServer

  @impl HighWire.Ble.Adapter
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  @impl HighWire.Ble.Adapter
  def scan(pid), do: GenServer.call(pid, :scan)
  @impl HighWire.Ble.Adapter
  def advertise(pid, _advert), do: GenServer.call(pid, :advertise)
  @impl HighWire.Ble.Adapter
  def connect(pid, key, _timeout, _attempt), do: GenServer.call(pid, {:connect, key})
  @impl HighWire.Ble.Adapter
  def disconnect(pid, link), do: GenServer.call(pid, {:disconnect, link})
  @impl HighWire.Ble.Adapter
  def send_data(_pid, _link, _data), do: :ok

  @impl true
  def init(opts) do
    state = %{
      owner: Keyword.fetch!(opts, :owner),
      test: Keyword.get(opts, :test),
      keys: Keyword.get(opts, :discover_keys, []),
      remaining_failures: Keyword.get(opts, :fail_connects, 0)
    }

    if state.test do
      send(state.test, {:stub_adapter, self()})
      send(state.test, {:ble_adapter_started, self(), Keyword.get(opts, :public_key)})
    end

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
    if state.test do
      send(state.test, {:connect_attempt, key})
      send(state.test, {:connect_time, key, System.monotonic_time(:millisecond)})
    end

    if state.remaining_failures > 0 do
      {:reply, {:error, :not_found}, %{state | remaining_failures: state.remaining_failures - 1}}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:disconnect, link}, _from, state) do
    if state.test, do: send(state.test, {:adapter_disconnect, link})
    {:reply, :ok, state}
  end
end
