defmodule HighWire.Ble do
  @moduledoc """
  The BLE transport core: discovery, policy, loopback bridge and links.

  Each BLE link carries one SSB connection, made invisible to erlbutt by
  turning it into an ordinary loopback TCP connection (see
  `HighWire.Ble.Engine` and `HighWire.Ble.Link`).

  Outbound dials use a loopback listener opened before the BLE connect,
  and a dial task calling `ssb_peer:start/3` over erpc. Inbound links
  connect to our own erlbutt listener. Outbound is off when there is no
  engine node, and turns off when erpc answers `:no_engine`.

  Options:

    * `adapter:` - adapter module (see `HighWire.Ble.Adapter`)
    * `adapter_opts:` - options for the adapter, without `owner` and
      `public_key`, which are added here
    * `public_key:` - our raw 32-byte public key
    * `known_keys:` - raw public keys we may dial
    * `engine_node:` / `engine_port:` - defaults from `Sidecar`
    * `dial_timeout:` - erpc timeout for the dial task
    * `name:` - optional process name
  """

  use GenServer

  alias HighWire.Ble.{Engine, Link, Policy}
  alias HighWire.SSB.Sidecar

  @default_dial_timeout 60_000

  def start_link(opts) do
    case Keyword.get(opts, :name) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "A short view of the links, pending dials and outbound state."
  def status(pid), do: GenServer.call(pid, :status)

  @impl true
  def init(opts) do
    public_key = Keyword.fetch!(opts, :public_key)
    adapter = Keyword.fetch!(opts, :adapter)
    adapter_opts = Keyword.get(opts, :adapter_opts, [])

    {:ok, adapter_pid} =
      adapter.start_link(Keyword.merge(adapter_opts, owner: self(), public_key: public_key))

    engine_node = Keyword.get(opts, :engine_node, Sidecar.engine_node())

    state = %{
      adapter: adapter,
      adapter_pid: adapter_pid,
      public_key: public_key,
      known: MapSet.new(Keyword.get(opts, :known_keys, [])),
      engine_node: engine_node,
      engine_port: Keyword.get(opts, :engine_port, Sidecar.port()),
      outbound: not is_nil(engine_node),
      dial_timeout: Keyword.get(opts, :dial_timeout, @default_dial_timeout),
      policy: Policy.new(Keyword.take(opts, [:max_dials, :retry_base_ms, :retry_max_ms])),
      nearby: MapSet.new(),
      links: %{},
      pending: %{}
    }

    send(self(), :start_ble)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    links =
      state.links
      |> Map.values()
      |> Enum.map(&%{key: &1.key, role: &1.role})

    {:reply,
     %{
       links: links,
       pending: Map.keys(state.pending),
       outbound: state.outbound,
       nearby: MapSet.to_list(state.nearby)
     }, state}
  end

  @impl true
  def handle_info(:start_ble, state) do
    _ = state.adapter.advertise(state.adapter_pid, %{key: state.public_key})
    _ = state.adapter.scan(state.adapter_pid)
    {:noreply, state}
  end

  def handle_info(
        {:ble_discovered, adapter_pid, %{key: key}},
        %{adapter_pid: adapter_pid} = state
      )
      when key != state.public_key do
    state = %{state | nearby: MapSet.put(state.nearby, key)}
    {:noreply, maybe_dial(state)}
  end

  def handle_info(
        {:ble_up, adapter_pid, ble_link, %{key: key, role: :central}},
        %{adapter_pid: adapter_pid} = state
      ) do
    {:noreply, outbound_up(state, key, ble_link)}
  end

  def handle_info(
        {:ble_up, adapter_pid, ble_link, %{key: key, role: :peripheral}},
        %{adapter_pid: adapter_pid} = state
      ) do
    {:noreply, inbound_up(state, key, ble_link)}
  end

  def handle_info({:ble_failed, adapter_pid, key, _reason}, %{adapter_pid: adapter_pid} = state) do
    {:noreply, fail_pending(state, key, :connect_failed)}
  end

  def handle_info({:ble_data, adapter_pid, ble_link, data}, %{adapter_pid: adapter_pid} = state) do
    case Map.get(state.links, ble_link) do
      %{pid: pid} -> Link.ble_data(pid, data)
      nil -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:ble_down, adapter_pid, ble_link, reason}, %{adapter_pid: adapter_pid} = state) do
    {:noreply, ble_down(state, ble_link, reason)}
  end

  def handle_info({:ble_accepted, key, socket}, state) do
    {:noreply, accepted(state, key, socket)}
  end

  def handle_info({:ble_dial_result, key, result}, state) do
    {:noreply, dial_result(state, key, result)}
  end

  def handle_info(:retry_dials, state) do
    {:noreply, maybe_dial(state)}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {:noreply, link_down(state, ref, pid)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.pending, fn {_key, pending} -> cleanup_pending(state, pending) end)
    Enum.each(state.links, fn {_ble_link, link} -> stop_link(link.pid) end)

    if Process.alive?(state.adapter_pid) do
      try do
        GenServer.stop(state.adapter_pid, :normal)
      catch
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  # -- outbound -----------------------------------------------------------

  defp maybe_dial(state) do
    if state.outbound do
      now = System.monotonic_time(:millisecond)

      nearby =
        state.nearby
        |> MapSet.to_list()
        |> Enum.filter(&(state.public_key < &1))

      keys = Policy.choose(state.policy, nearby, state.known, connected_keys(state), now)
      Enum.reduce(keys, state, &start_dial(&2, &1, now))
    else
      state
    end
  end

  defp connected_keys(state) do
    link_keys = Map.values(state.links) |> Enum.map(& &1.key)
    MapSet.new(link_keys ++ Map.keys(state.pending))
  end

  defp start_dial(state, key, now) do
    case :gen_tcp.listen(0, [
           :binary,
           ip: {127, 0, 0, 1},
           active: false,
           packet: :raw,
           reuseaddr: true
         ]) do
      {:ok, listener} ->
        {:ok, port} = :inet.port(listener)
        owner = self()
        spawn(fn -> accept_once(listener, key, owner) end)

        pending = %{listener: listener, port: port, ble_link: nil, sock: nil}

        state = %{
          state
          | pending: Map.put(state.pending, key, pending),
            policy: Policy.dial_started(state.policy, key)
        }

        case state.adapter.connect(state.adapter_pid, key) do
          :ok -> state
          {:error, _reason} -> fail_pending(state, key, :connect_failed)
        end

      {:error, _reason} ->
        %{state | policy: Policy.dial_failed(state.policy, key, now)}
    end
  end

  defp accept_once(listener, key, owner) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        case :gen_tcp.controlling_process(socket, owner) do
          :ok -> send(owner, {:ble_accepted, key, socket})
          {:error, _reason} -> :gen_tcp.close(socket)
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp outbound_up(state, key, ble_link) do
    case Map.get(state.pending, key) do
      nil ->
        _ = state.adapter.disconnect(state.adapter_pid, ble_link)
        state

      pending ->
        state = put_in(state.pending[key], %{pending | ble_link: ble_link})
        state = maybe_start_link(state, key)
        start_dial_task(state, key, pending.port)
        state
    end
  end

  defp start_dial_task(state, key, loopback_port) do
    parent = self()
    node = state.engine_node
    timeout = state.dial_timeout

    spawn(fn ->
      result = Engine.dial(loopback_port, key, node: node, timeout: timeout)
      send(parent, {:ble_dial_result, key, result})
    end)
  end

  defp accepted(state, key, socket) do
    case Map.get(state.pending, key) do
      nil ->
        :gen_tcp.close(socket)
        state

      %{listener: listener} = pending ->
        if listener, do: :gen_tcp.close(listener)
        state = put_in(state.pending[key], %{pending | listener: nil, sock: socket})
        maybe_start_link(state, key)
    end
  end

  defp maybe_start_link(state, key) do
    case Map.get(state.pending, key) do
      %{ble_link: ble_link, sock: socket} when not is_nil(ble_link) and not is_nil(socket) ->
        start_link_on(state, key, ble_link, socket, :central)

      _other ->
        state
    end
  end

  defp dial_result(state, key, {:ok, _pid}) do
    if Map.has_key?(state.pending, key) do
      state = %{state | pending: Map.delete(state.pending, key)}
      %{state | policy: Policy.dial_ok(state.policy, key)}
    else
      state
    end
  end

  defp dial_result(state, key, {:error, reason}) do
    state = fail_pending(state, key, reason)
    if reason == :no_engine, do: %{state | outbound: false}, else: state
  end

  defp dial_result(state, key, _other), do: dial_result(state, key, {:error, :dial_failed})

  defp schedule_retry(state, key) do
    now = System.monotonic_time(:millisecond)

    case Policy.next_retry_at(state.policy, key) do
      nil ->
        state

      next_at ->
        _timer = Process.send_after(self(), :retry_dials, max(next_at - now, 0))
        state
    end
  end

  # -- inbound ------------------------------------------------------------

  defp inbound_up(state, key, ble_link) do
    case Engine.inbound_connect(state.engine_port) do
      {:ok, socket} ->
        start_link_on(state, key, ble_link, socket, :peripheral)

      {:error, _reason} ->
        _ = state.adapter.disconnect(state.adapter_pid, ble_link)
        state
    end
  end

  # -- links --------------------------------------------------------------

  defp start_link_on(state, key, ble_link, socket, role) do
    opts = [
      adapter: state.adapter,
      adapter_pid: state.adapter_pid,
      ble_link: ble_link,
      socket: socket
    ]

    case Link.start_link(opts) do
      {:ok, pid} ->
        case :gen_tcp.controlling_process(socket, pid) do
          :ok ->
            Link.activate(pid)
            ref = Process.monitor(pid)
            link = %{pid: pid, ref: ref, key: key, role: role}
            %{state | links: Map.put(state.links, ble_link, link)}

          {:error, _reason} ->
            stop_link(pid)
            _ = state.adapter.disconnect(state.adapter_pid, ble_link)
            state
        end

      {:error, _reason} ->
        :gen_tcp.close(socket)
        _ = state.adapter.disconnect(state.adapter_pid, ble_link)
        state
    end
  end

  defp ble_down(state, ble_link, reason) do
    case Map.get(state.links, ble_link) do
      %{pid: pid} ->
        Link.ble_down(pid, reason)
        state

      nil ->
        case pending_by_link(state, ble_link) do
          nil -> state
          key -> fail_pending(state, key, :ble_down)
        end
    end
  end

  defp link_down(state, ref, pid) do
    case Enum.find(state.links, fn {_ble_link, link} -> link.pid == pid and link.ref == ref end) do
      {ble_link, _link} ->
        state = %{state | links: Map.delete(state.links, ble_link)}

        case pending_by_link(state, ble_link) do
          nil -> state
          key -> fail_pending(state, key, :link_closed)
        end

      nil ->
        state
    end
  end

  defp pending_by_link(state, ble_link) do
    Enum.find_value(state.pending, fn
      {key, %{ble_link: ^ble_link}} -> key
      _other -> nil
    end)
  end

  defp fail_pending(state, key, reason) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state.pending, key) do
      nil ->
        state

      pending ->
        state = %{state | pending: Map.delete(state.pending, key)}
        cleanup_pending(state, pending)
        state = %{state | policy: Policy.dial_failed(state.policy, key, now)}
        if reason == :no_engine, do: state, else: schedule_retry(state, key)
    end
  end

  defp cleanup_pending(state, pending) do
    if pending.listener, do: :gen_tcp.close(pending.listener)

    case pending.ble_link do
      nil ->
        if pending.sock, do: :gen_tcp.close(pending.sock)

      ble_link ->
        case Map.get(state.links, ble_link) do
          %{pid: pid} -> stop_link(pid)
          nil -> if pending.sock, do: :gen_tcp.close(pending.sock)
        end

        _ = state.adapter.disconnect(state.adapter_pid, ble_link)
        :ok
    end
  end

  defp stop_link(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end
end
