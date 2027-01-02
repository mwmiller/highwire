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

  When `engine_node:` and `engine_port:` are not given, HighWire reads
  them from `Sidecar` and follows changes, such as an engine restart on
  a new node or port. Pending dials fail and retry on the new engine.

  A pending dial has a per-attempt reference, so a late dial result is
  ignored. A pending dial that does not finish in time fails and backs
  off. A peer that erlbutt already holds (for example over TCP) is
  skipped and tried again after the retry base delay.

  The process traps exits so `terminate/2` runs on shutdown. If the
  adapter exits, the process stops with the same reason.

  Options:

    * `adapter:` - adapter module (see `HighWire.Ble.Adapter`)
    * `adapter_opts:` - options for the adapter, without `owner` and
      `public_key`, which are added here
    * `public_key:` - our raw 32-byte public key
    * `known_keys:` - raw public keys we may dial, or `:contacts`
      (the default) to use the active account's follow list, minus
      feeds it blocks and itself; the set refreshes when the Timeline
      publishes a new snapshot and when `refresh_known/1` is called
    * `contacts_source:` - function returning the contacts map for
      `:contacts` mode (default `&HighWire.Timeline.viewer/0`), for
      tests
    * `engine_node:` / `engine_port:` - fixed values; when omitted,
      HighWire reads them from `Sidecar` and follows changes
    * `engine_sync_ms:` - how often to re-read the sidecar engine node
      and port, in milliseconds (default 5_000)
    * `dial_timeout:` - erpc timeout for the dial task
    * `connect_timeout:` - timeout for the BLE connect, in milliseconds
    * `pending_timeout:` - total timeout for a pending dial after the
      BLE link is up, in milliseconds
    * `max_dials:` - most BLE dials in flight at once (default 3)
    * `retry_base_ms:` - wait before retrying a failed dial, in
      milliseconds (default 30_000)
    * `retry_max_ms:` - longest wait between retries of one key, in
      milliseconds (default 300_000)
    * `listen:` - function that opens the loopback listener (default
      `:gen_tcp.listen/2`), for tests
    * `link_start:` - function that starts a link process (default
      `&Link.start_link/1`), for tests
    * `name:` - optional process name
  """

  use GenServer

  require Logger

  alias HighWire.Ble.{Engine, KnownKeys, Link, Policy, Settings}
  alias HighWire.SSB.{Identities, Keys, Sidecar}
  alias HighWire.Timeline

  @default_dial_timeout 60_000
  @default_connect_timeout 30_000
  @default_engine_sync_ms 5_000
  @pending_margin 10_000

  @doc """
  Whether the BLE transport is configured to run.

  The saved setting wins; with none saved, the config `enabled` key is the
  default.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    case Settings.enabled() do
      enabled when is_boolean(enabled) -> enabled
      nil -> Keyword.get(config(), :enabled, false)
    end
  end

  @doc "The configured adapter module, or nil."
  @spec adapter() :: module() | nil
  def adapter, do: Keyword.get(config(), :adapter)

  @doc "Whether the BLE transport can run: enabled, with an adapter and a sidecar."
  @spec configured?() :: boolean()
  def configured?, do: enabled?() and not is_nil(adapter()) and Sidecar.enabled?()

  defp config, do: Application.get_env(:highwire, :ble, [])

  @doc "The raw public key of the active identity, or nil."
  @spec public_key() :: binary() | nil
  def public_key do
    case Identities.active_id() do
      id when is_binary(id) -> Keys.id_to_public(id)
      _ -> nil
    end
  rescue
    _error -> nil
  end

  @doc "Start the child with the application config and the active identity."
  @spec start_link() :: GenServer.on_start()
  def start_link do
    with key when not is_nil(key) <- public_key(),
         module when not is_nil(module) <- adapter() do
      start_link(app_opts(key, module))
    else
      _ -> :ignore
    end
  end

  def start_link(opts) do
    case Keyword.get(opts, :name) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  defp app_opts(public_key, adapter) do
    cfg = config()

    [
      adapter: adapter,
      adapter_opts: Keyword.get(cfg, :adapter_opts, []),
      public_key: public_key,
      name: __MODULE__
    ] ++
      Keyword.take(cfg, [
        :known_keys,
        :engine_sync_ms,
        :dial_timeout,
        :connect_timeout,
        :pending_timeout,
        :max_dials,
        :retry_base_ms,
        :retry_max_ms
      ])
  end

  @doc """
  Save the on/off setting and start or stop the BLE child to match.

  Returns the result of starting or stopping the child.
  """
  @spec set_enabled(boolean()) :: :ok | {:error, term()}
  def set_enabled(enabled) when is_boolean(enabled) do
    case Settings.put_enabled(enabled) do
      :ok -> if enabled, do: start_child(), else: stop_child()
      {:error, _reason} = error -> error
    end
  end

  @doc "Start the BLE child under the application supervisor when configured."
  @spec start_child() :: :ok | {:error, term()}
  def start_child do
    if configured?() and not is_nil(public_key()), do: ensure_child(), else: :ok
  end

  @doc "Stop the BLE child under the application supervisor."
  @spec stop_child() :: :ok | {:error, term()}
  def stop_child do
    case Supervisor.terminate_child(HighWire.Supervisor, __MODULE__) do
      {:error, :not_found} -> :ok
      other -> other
    end
  end

  @doc "Run by the sidecar when an engine is ready: start BLE and refresh its engine address."
  @spec sidecar_ready() :: :ok
  def sidecar_ready do
    _ = start_child()
    refresh_engine()
    :ok
  end

  @doc "Re-read the sidecar engine node and port now."
  @spec refresh_engine() :: :ok
  def refresh_engine do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      _pid -> GenServer.cast(__MODULE__, :sync_engine_now)
    end
  end

  @doc "A short view of the links, pending dials and outbound state."
  def status(pid), do: GenServer.call(pid, :status)

  @doc "Re-read the known key set from contacts now."
  @spec refresh_known(GenServer.server()) :: :ok
  def refresh_known(pid), do: GenServer.cast(pid, :refresh_known)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    public_key = Keyword.fetch!(opts, :public_key)
    adapter = Keyword.fetch!(opts, :adapter)
    adapter_opts = Keyword.get(opts, :adapter_opts, [])

    {:ok, adapter_pid} =
      adapter.start_link(Keyword.merge(adapter_opts, owner: self(), public_key: public_key))

    engine_node_opt = Keyword.fetch(opts, :engine_node)
    engine_port_opt = Keyword.fetch(opts, :engine_port)
    engine_node = resolve_node_opt(engine_node_opt)
    engine_port = resolve_port_opt(engine_port_opt)
    dial_timeout = Keyword.get(opts, :dial_timeout, @default_dial_timeout)
    {known_mode, known, contacts_source} = known_source(opts)

    state = %{
      adapter: adapter,
      adapter_pid: adapter_pid,
      public_key: public_key,
      known: known,
      known_mode: known_mode,
      contacts_source: contacts_source,
      engine_node_opt: engine_node_opt,
      engine_port_opt: engine_port_opt,
      engine_node: engine_node,
      engine_port: engine_port,
      engine_sync_ms: Keyword.get(opts, :engine_sync_ms, @default_engine_sync_ms),
      outbound: not is_nil(engine_node),
      connect_timeout: Keyword.get(opts, :connect_timeout, @default_connect_timeout),
      dial_timeout: dial_timeout,
      pending_timeout: Keyword.get(opts, :pending_timeout, dial_timeout + @pending_margin),
      policy: Policy.new(Keyword.take(opts, [:max_dials, :retry_base_ms, :retry_max_ms])),
      listen: Keyword.get(opts, :listen, &:gen_tcp.listen/2),
      link_start: Keyword.get(opts, :link_start, &Link.start_link/1),
      nearby: MapSet.new(),
      skipped: %{},
      retry_timer: nil,
      retry_at: nil,
      links: %{},
      pending: %{},
      early: %{}
    }

    if following?(state), do: Process.send_after(self(), :sync_engine, state.engine_sync_ms)

    if known_mode == :contacts and Process.whereis(HighWire.PubSub) do
      _ = Phoenix.PubSub.subscribe(HighWire.PubSub, Timeline.topic())
    end

    send(self(), :start_ble)
    {:ok, state}
  end

  @impl true
  def handle_cast(:refresh_known, %{known_mode: :contacts} = state) do
    {:noreply, update_known(state, KnownKeys.keys(state.contacts_source.()))}
  end

  def handle_cast(:refresh_known, state), do: {:noreply, state}

  def handle_cast(:sync_engine_now, state) do
    {:noreply, sync_engine(state)}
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
        {:ble_up, adapter_pid, ble_link, %{key: key, role: :central} = info},
        %{adapter_pid: adapter_pid} = state
      ) do
    {:noreply, outbound_up(state, key, ble_link, Map.get(info, :attempt))}
  end

  def handle_info(
        {:ble_up, adapter_pid, ble_link, %{key: key, role: :peripheral}},
        %{adapter_pid: adapter_pid} = state
      ) do
    {:noreply, inbound_up(state, key, ble_link)}
  end

  def handle_info(
        {:ble_failed, adapter_pid, key, _reason, attempt},
        %{adapter_pid: adapter_pid} = state
      ) do
    {:noreply, fail_if_attempt(state, key, attempt, :connect_failed)}
  end

  def handle_info({:ble_data, adapter_pid, ble_link, data}, %{adapter_pid: adapter_pid} = state) do
    case Map.get(state.links, ble_link) do
      %{pid: pid} ->
        Link.ble_data(pid, data)
        {:noreply, state}

      nil ->
        if pending_by_link(state, ble_link) do
          early = Map.update(state.early, ble_link, [data], &[data | &1])
          {:noreply, %{state | early: early}}
        else
          {:noreply, state}
        end
    end
  end

  def handle_info({:ble_down, adapter_pid, ble_link, reason}, %{adapter_pid: adapter_pid} = state) do
    {:noreply, ble_down(state, ble_link, reason)}
  end

  def handle_info({:ble_accepted, key, attempt, socket}, state) do
    {:noreply, accepted(state, key, attempt, socket)}
  end

  def handle_info({:ble_dial_result, attempt, key, result}, state) do
    {:noreply, dial_result(state, key, attempt, result)}
  end

  def handle_info({:connect_timeout, key, attempt}, state) do
    case Map.get(state.pending, key) do
      %{attempt: ^attempt, ble_link: nil} ->
        {:noreply, maybe_dial(fail_pending(state, key, :timeout))}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info({:pending_timeout, key, attempt}, state) do
    case Map.get(state.pending, key) do
      %{attempt: ^attempt, ble_link: ble_link} when not is_nil(ble_link) ->
        {:noreply, maybe_dial(fail_pending(state, key, :timeout))}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info(:retry_dials, state) do
    state = maybe_dial(%{state | retry_timer: nil, retry_at: nil})
    {:noreply, schedule_next_retry(state)}
  end

  def handle_info({:expire_skip, key, ref}, state) do
    case Map.get(state.skipped, key) do
      %{ref: ^ref} ->
        {:noreply, maybe_dial(%{state | skipped: Map.delete(state.skipped, key)})}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info(:sync_engine, state) do
    state = sync_engine(state)
    Process.send_after(self(), :sync_engine, state.engine_sync_ms)
    {:noreply, state}
  end

  def handle_info({Timeline, :updated, payload}, %{known_mode: :contacts} = state) do
    {:noreply, update_known(state, KnownKeys.keys(payload))}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    {:noreply, link_down(state, ref, pid, reason)}
  end

  def handle_info({:EXIT, pid, reason}, %{adapter_pid: pid} = state) do
    {:stop, reason, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    pending_links =
      state.pending
      |> Map.values()
      |> Enum.map(& &1.ble_link)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    Enum.each(state.pending, fn {_key, pending} -> cleanup_pending(state, pending) end)

    Enum.each(state.links, fn {ble_link, link} ->
      unless MapSet.member?(pending_links, ble_link), do: stop_link(link.pid)
    end)

    if Process.alive?(state.adapter_pid) do
      try do
        GenServer.stop(state.adapter_pid, :normal)
      catch
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  # -- known keys ---------------------------------------------------------

  defp known_source(opts) do
    case Keyword.get(opts, :known_keys, :contacts) do
      :contacts ->
        source = Keyword.get(opts, :contacts_source, &Timeline.viewer/0)
        {:contacts, KnownKeys.keys(source.()), source}

      keys when is_list(keys) ->
        {:fixed, MapSet.new(keys), nil}
    end
  end

  defp update_known(state, known) do
    if known == state.known do
      state
    else
      state = %{state | known: known}
      maybe_dial(state)
    end
  end

  # -- engine -------------------------------------------------------------

  defp following?(state), do: state.engine_node_opt == :error or state.engine_port_opt == :error
  defp following_node?(state), do: state.engine_node_opt == :error

  defp resolve_node(state), do: resolve_node_opt(state.engine_node_opt)
  defp resolve_port(state), do: resolve_port_opt(state.engine_port_opt)
  defp resolve_node_opt({:ok, node}), do: node
  defp resolve_node_opt(:error), do: Sidecar.engine_node()
  defp resolve_port_opt({:ok, port}), do: port
  defp resolve_port_opt(:error), do: Sidecar.port()

  defp sync_engine(state) do
    node = resolve_node(state)
    port = resolve_port(state)

    changed? = node != state.engine_node or port != state.engine_port
    outbound = if following_node?(state), do: not is_nil(node), else: state.outbound
    outbound_changed? = outbound != state.outbound

    state = %{state | engine_node: node, engine_port: port, outbound: outbound}

    cond do
      changed? ->
        state
        |> abort_pending_dials()
        |> stop_links()
        |> maybe_dial()

      outbound_changed? and outbound ->
        maybe_dial(state)

      true ->
        state
    end
  end

  defp stop_links(state) do
    Enum.each(state.links, fn {_ble_link, link} ->
      Logger.info("BLE link down key=#{key_short(link.key)} reason=:engine_changed")
      stop_link(link.pid)
    end)

    %{state | links: %{}, early: %{}}
  end

  defp ensure_child do
    case Supervisor.restart_child(HighWire.Supervisor, __MODULE__) do
      {:ok, _pid} ->
        :ok

      {:error, :running} ->
        :ok

      {:error, :not_found} ->
        case Supervisor.start_child(HighWire.Supervisor, HighWire.Application.ble_child_spec()) do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          {:error, :already_present} -> :ok
          other -> other
        end

      other ->
        other
    end
  end

  defp abort_pending_dials(state) do
    state.pending
    |> Map.keys()
    |> Enum.reduce(state, fn key, st ->
      case Map.get(st.pending, key) do
        nil ->
          st

        pending ->
          cancel_timer(pending.timer)
          st = %{st | pending: Map.delete(st.pending, key)}
          st = cleanup_pending(st, pending)
          %{st | policy: Policy.dial_ok(st.policy, key)}
      end
    end)
  end

  # -- outbound -----------------------------------------------------------

  defp maybe_dial(state) do
    if state.outbound, do: dial_next(state), else: state
  end

  defp dial_next(state), do: dial_next(state, MapSet.new())

  defp dial_next(state, tried) do
    now = System.monotonic_time(:millisecond)

    nearby =
      state.nearby
      |> MapSet.to_list()
      |> Enum.reject(&MapSet.member?(tried, &1))
      |> Enum.filter(&(state.public_key < &1))

    case Policy.choose(state.policy, nearby, state.known, connected_keys(state), now) do
      [] ->
        state

      keys ->
        state = Enum.reduce(keys, state, &start_dial(&2, &1, now))
        tried = Enum.reduce(keys, tried, &MapSet.put(&2, &1))

        if Enum.any?(keys, &Policy.inflight?(state.policy, &1)) do
          dial_next(state, tried)
        else
          state
        end
    end
  end

  defp connected_keys(state) do
    link_keys = Map.values(state.links) |> Enum.map(& &1.key)
    MapSet.new(link_keys ++ Map.keys(state.skipped))
  end

  defp start_dial(state, key, now) do
    case state.listen.(0, [
           :binary,
           ip: {127, 0, 0, 1},
           active: false,
           packet: :raw,
           reuseaddr: true
         ]) do
      {:ok, listener} ->
        {:ok, port} = :inet.port(listener)
        attempt = make_ref()
        owner = self()
        spawn(fn -> accept_once(listener, key, attempt, owner) end)

        timer =
          Process.send_after(self(), {:connect_timeout, key, attempt}, state.connect_timeout)

        pending = %{
          listener: listener,
          port: port,
          ble_link: nil,
          sock: nil,
          attempt: attempt,
          timer: timer,
          linked: false
        }

        state = %{
          state
          | pending: Map.put(state.pending, key, pending),
            policy: Policy.dial_started(state.policy, key)
        }

        case state.adapter.connect(state.adapter_pid, key, state.connect_timeout, attempt) do
          :ok -> state
          {:error, _reason} -> maybe_dial(fail_pending(state, key, :connect_failed))
        end

      {:error, _reason} ->
        state = %{state | policy: Policy.dial_failed(state.policy, key, now)}
        schedule_retry(state, key)
    end
  end

  defp accept_once(listener, key, attempt, owner) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        case :gen_tcp.controlling_process(socket, owner) do
          :ok -> send(owner, {:ble_accepted, key, attempt, socket})
          {:error, _reason} -> :gen_tcp.close(socket)
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp outbound_up(state, key, ble_link, attempt) do
    case Map.get(state.pending, key) do
      %{attempt: ^attempt, ble_link: nil} = pending ->
        accept_up(state, key, ble_link, pending)

      %{attempt: ^attempt, ble_link: ^ble_link} ->
        state

      _other ->
        disconnect(state, ble_link)
    end
  end

  defp accept_up(state, key, ble_link, pending) do
    cancel_timer(pending.timer)

    timer =
      Process.send_after(
        self(),
        {:pending_timeout, key, pending.attempt},
        state.pending_timeout
      )

    pending = %{pending | ble_link: ble_link, timer: timer}
    state = put_in(state.pending[key], pending)
    state = maybe_start_link(state, key)

    if Map.has_key?(state.pending, key) do
      start_dial_task(state, key, pending.port, pending.attempt)
    end

    state
  end

  defp start_dial_task(state, key, loopback_port, attempt) do
    parent = self()
    node = resolve_node(state)
    timeout = state.dial_timeout

    spawn(fn ->
      result =
        try do
          Engine.dial(loopback_port, key, node: node, timeout: timeout)
        rescue
          _error -> {:error, :dial_failed}
        catch
          _kind, _reason -> {:error, :dial_failed}
        end

      send(parent, {:ble_dial_result, attempt, key, result})
    end)
  end

  defp accepted(state, key, attempt, socket) do
    case Map.get(state.pending, key) do
      %{attempt: ^attempt, sock: nil, listener: listener} = pending ->
        if listener, do: :gen_tcp.close(listener)
        state = put_in(state.pending[key], %{pending | listener: nil, sock: socket})
        maybe_start_link(state, key)

      _other ->
        :gen_tcp.close(socket)
        state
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

  defp dial_result(state, key, attempt, result) do
    case Map.get(state.pending, key) do
      %{attempt: ^attempt} = pending ->
        case result do
          {:ok, _pid} ->
            cancel_timer(pending.timer)
            state = %{state | pending: Map.delete(state.pending, key)}
            state = %{state | policy: Policy.dial_ok(state.policy, key)}
            maybe_dial(state)

          {:error, :already_connected} ->
            maybe_dial(skip_pending(state, key, pending))

          {:error, reason} ->
            maybe_dial(fail_pending(state, key, reason))

          _other ->
            maybe_dial(fail_pending(state, key, :dial_failed))
        end

      _other ->
        state
    end
  end

  defp skip_pending(state, key, pending) do
    cancel_timer(pending.timer)
    state = %{state | pending: Map.delete(state.pending, key)}
    state = cleanup_pending(state, pending)
    state = %{state | policy: Policy.dial_ok(state.policy, key)}
    mark_skipped(state, key)
  end

  defp mark_skipped(state, key) do
    case Map.get(state.skipped, key) do
      %{timer: old_timer} -> cancel_timer(old_timer)
      nil -> :ok
    end

    ref = make_ref()
    timer = Process.send_after(self(), {:expire_skip, key, ref}, state.policy.retry_base_ms)
    %{state | skipped: Map.put(state.skipped, key, %{timer: timer, ref: ref})}
  end

  defp schedule_retry(state, key) do
    now = System.monotonic_time(:millisecond)

    case Policy.next_retry_at(state.policy, key) do
      nil -> state
      next_at -> schedule_retry_at(state, next_at, now)
    end
  end

  defp schedule_next_retry(state) do
    now = System.monotonic_time(:millisecond)

    next_at =
      state.policy.failures
      |> Map.values()
      |> Enum.map(& &1.next_at)
      |> Enum.filter(&(&1 > now))
      |> Enum.min(fn -> nil end)

    case next_at do
      nil -> state
      next_at -> schedule_retry_at(state, next_at, now)
    end
  end

  defp schedule_retry_at(state, next_at, now) do
    if is_nil(state.retry_at) or next_at < state.retry_at do
      cancel_timer(state.retry_timer)
      timer = Process.send_after(self(), :retry_dials, max(next_at - now, 0))
      %{state | retry_timer: timer, retry_at: next_at}
    else
      state
    end
  end

  # -- inbound ------------------------------------------------------------

  defp inbound_up(state, key, ble_link) do
    case Engine.inbound_connect(resolve_port(state)) do
      {:ok, socket} ->
        start_link_on(state, key, ble_link, socket, :peripheral)

      {:error, _reason} ->
        disconnect(state, ble_link)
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

    case state.link_start.(opts) do
      {:ok, pid} ->
        case :gen_tcp.controlling_process(socket, pid) do
          :ok ->
            Link.activate(pid)
            ref = Process.monitor(pid)
            link = %{pid: pid, ref: ref, key: key, role: role}

            Logger.info("BLE link up key=#{key_short(key)} role=#{role}")

            state = %{
              state
              | links: Map.put(state.links, ble_link, link),
                early: flush_early(state.early, ble_link, pid)
            }

            mark_linked(state, key, ble_link)

          {:error, _reason} ->
            stop_link(pid)
            start_link_failed(mark_linked(state, key, ble_link), key, role)
        end

      {:error, _reason} ->
        :gen_tcp.close(socket)

        state =
          if role == :peripheral, do: disconnect(state, ble_link), else: state

        start_link_failed(state, key, role)
    end
  end

  defp flush_early(early, ble_link, pid) do
    case Map.pop(early, ble_link) do
      {nil, _early} ->
        early

      {data, early} ->
        data
        |> Enum.reverse()
        |> Enum.each(fn chunk -> Link.ble_data(pid, chunk) end)

        early
    end
  end

  defp mark_linked(state, key, ble_link) do
    case Map.get(state.pending, key) do
      %{ble_link: ^ble_link} = pending ->
        %{state | pending: Map.put(state.pending, key, %{pending | linked: true})}

      _other ->
        state
    end
  end

  defp disconnect(state, ble_link) do
    _ = state.adapter.disconnect(state.adapter_pid, ble_link)
    state
  end

  defp start_link_failed(state, key, :central), do: fail_pending(state, key, :link_start_failed)
  defp start_link_failed(state, _key, :peripheral), do: state

  defp ble_down(state, ble_link, reason) do
    case Map.get(state.links, ble_link) do
      %{pid: pid} = link ->
        state = put_in(state, [:links, ble_link], Map.put(link, :down_reason, reason))
        Link.ble_down(pid)
        state

      nil ->
        case pending_by_link(state, ble_link) do
          nil -> state
          key -> maybe_dial(fail_pending(state, key, :ble_down))
        end
    end
  end

  defp link_down(state, ref, pid, monitor_reason) do
    case Enum.find(state.links, fn {_ble_link, link} -> link.pid == pid and link.ref == ref end) do
      {ble_link, link} ->
        reason = Map.get(link, :down_reason, monitor_reason)
        Logger.info("BLE link down key=#{key_short(link.key)} reason=#{inspect(reason)}")
        state = %{state | links: Map.delete(state.links, ble_link)}

        state =
          case pending_by_link(state, ble_link) do
            nil -> state
            key -> fail_pending(state, key, :link_closed)
          end

        maybe_dial(state)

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

  defp fail_if_attempt(state, key, attempt, reason) do
    case Map.get(state.pending, key) do
      %{attempt: ^attempt} -> maybe_dial(fail_pending(state, key, reason))
      _other -> state
    end
  end

  defp fail_pending(state, key, reason) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state.pending, key) do
      nil ->
        state

      pending ->
        Logger.warning("BLE dial failed key=#{key_short(key)} reason=#{inspect(reason)}")

        cancel_timer(pending.timer)
        state = %{state | pending: Map.delete(state.pending, key)}
        state = cleanup_pending(state, pending)
        state = %{state | policy: Policy.dial_failed(state.policy, key, now)}

        if reason == :no_engine do
          %{state | outbound: false}
        else
          schedule_retry(state, key)
        end
    end
  end

  defp cleanup_pending(state, pending) do
    if pending.listener, do: :gen_tcp.close(pending.listener)

    case pending.ble_link do
      nil ->
        if pending.sock, do: :gen_tcp.close(pending.sock)
        state

      ble_link ->
        state = %{state | early: Map.delete(state.early, ble_link)}

        case Map.get(state.links, ble_link) do
          %{pid: pid} ->
            stop_link(pid)
            state

          nil ->
            # `linked` is set once a Link process took the socket. That Link
            # either started and then exited, or failed after start_link and
            # was stopped here; in both cases Link.terminate/2 already did
            # the adapter.disconnect, so skip it here.
            unless pending.linked do
              _ = state.adapter.disconnect(state.adapter_pid, ble_link)
            end

            state
        end
    end
  end

  @doc "A short display form of a raw public key."
  @spec key_short(binary()) :: String.t()
  def key_short(key) when is_binary(key) do
    key |> Base.encode64() |> String.slice(0, 8) |> Kernel.<>("…")
  end

  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) do
    _ = Process.cancel_timer(timer)
    :ok
  end

  defp stop_link(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end
end
