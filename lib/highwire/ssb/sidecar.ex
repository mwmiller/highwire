defmodule HighWire.SSB.Sidecar do
  @moduledoc """
  Boots and supervises the local erlbutt node as an external OS process,
  or attaches to one that is already running.

    1. probe the well-known config port (default 8899): if it answers
       SHS + `whoami` with the local node's own keypair, attach — no
       spawn (this is how Patchwork attaches to an existing ssb-server,
       but here HighWire spawns its own engine when absent)
    2. otherwise, if the port is held by some foreign process, spawn on
       an ephemeral loopback port instead of dying with `eaddrinuse`
    3. spawn failures and unexpected exits retry with backoff instead of
       going `:down` forever

    An attached engine is not this VM's child, so no `exit_status` ever
    arrives for it. While attached, the sidecar checks the engine it
    holds — its pid, or the port when the engine is foreign — and
    re-probes when that check fails, rather than reporting `:ready` at
    a dead port.

    The spawn's OS pid and port are recorded in `<home>/sidecar.json` so
    a crashed boot can find (and attach to) its own leftover engine on
    the next start instead of stacking another one — and a shutdown
    stops even an attached engine it owns, so nothing HighWire started
    outlives it.

    The engine this sidecar spawns is also a distributed node, named
    and cookied by the spawn, so the control surface reaches it over
    the one distribution connection (`HighWire.SSB.Erpc`) instead of a
    Secret Handshake per call. Only a spawned engine has that node: an
    attached one is not ours to name or cookie, so it keeps answering
    the muxrpc path. Distribution is best-effort on both halves — this
    VM starts it before the spawn when it can, and the engine starts it
    before its applications when it can; either half failing leaves
    `engine_node/0` nil and every caller exactly on the muxrpc path it
    had before, never a boot that does not happen.

    Status: `:disabled | :starting | :ready | :down` plus the first-run
    import states `:import_pending` (a JS `~/.ssb` store is waiting for
    a decision), `:importing` (erlbutt's converter is running) and
    `:import_failed`. Callers poll `status/0` and retry; nothing here
    blocks. The web layer's import gate turns the three import states
    into a redirect to `/import`, so nothing else has to know about
    them.
  """

  use GenServer, restart: :temporary

  require Logger

  alias HighWire.FirstRun
  alias HighWire.SSB.{Admin, Client, ConnSuppress, Identities, Import, Keys, Network}

  # How often an attached engine is checked. An attached engine answers
  # no exit_status here, and a reader polling status/0 should not keep
  # seeing :ready long after the port stopped answering; a few seconds
  # is both cheap (one kill -0 or TCP connect) and quick to recover.
  @health_check_ms 5_000

  # Wait after the engine answers before reading the dial ledger: the
  # dialer declares its schema during boot, and a fresh engine must not
  # be stopped by the sweep on its way up.
  @sweep_delay_ms 5_000

  def config, do: Application.get_env(:highwire, :ssb, [])

  def enabled?, do: Keyword.get(config(), :enabled, false)

  @spec port() :: non_neg_integer()
  def port do
    case Process.whereis(__MODULE__) do
      nil -> config_port()
      pid -> GenServer.call(pid, :port)
    end
  end

  @doc """
  The distributed node name of the engine this sidecar spawned, or
  `nil` when there is none to reach: the engine is disabled, it was
  attached rather than spawned (a leftover or foreign engine is not
  ours to name or cookie), or distribution would not start on one side
  or the other.

  Callers holding this name reach the engine with `erpc` over the one
  distribution connection — no Secret Handshake, nothing started per
  request. A `nil` answers the same as a call the engine refuses:
  fall back to the muxrpc client.
  """
  @spec engine_node() :: atom() | nil
  def engine_node do
    case Process.whereis(__MODULE__) do
      nil -> nil
      pid -> GenServer.call(pid, :engine_node)
    end
  end

  # The overrides file wins over dev.exs/runtime.exs: a network switch
  # rewrites it, and every local client (probe, dialer RPC, timeline)
  # must present the id the engine actually booted with.
  def net_id, do: Network.current_id()

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # The sidecar child is :temporary — a deliberate stop (engine surgery,
  # refresh runs) leaves no process behind. Callers poll this during
  # that window, so a missing process answers :down instead of taking
  # them down with a noproc exit.
  @doc "The sidecar's status, or `:down` when it is not running."
  @spec status() :: :disabled | :starting | :ready | :down | atom()
  def status do
    case Process.whereis(__MODULE__) do
      nil -> :down
      pid -> GenServer.call(pid, :status)
    end
  end

  @doc """
  Start the engine again: stop the one this sidecar holds, free its
  port, and boot a fresh one.

  The sidecar already retries an engine that stops answering, so this
  is the reader's way out of a boot that keeps failing — an engine left
  in a bad state, a port something still holds, a store the last
  attempt could not open — without quitting the app. Refused when there
  is no engine this app may run.
  """
  @spec restart() :: :ok | {:error, term()}
  def restart do
    cond do
      not enabled?() ->
        {:error, :disabled}

      not HighWire.spawn_engine?() ->
        {:error, :engine_not_owned}

      Process.whereis(__MODULE__) == nil ->
        with {:ok, _pid} <- start_child(), do: :ok

      true ->
        with :ok <- stop_and_free(),
             {:ok, _pid} <- start_child() do
          :ok
        end
    end
  end

  @doc """
  Run `fun` with the engine stopped, then start the engine again.

  Used for store surgery (the blob prune). With the engine disabled the
  work runs directly. Refused on an engine HighWire did not start — it
  belongs to another program. If the work fails or the engine does not
  start again, the error names the failure; the engine is started either
  way when it can be.
  """
  @spec with_stopped((-> result)) :: {:ok, result} | {:error, term()} when result: term()
  def with_stopped(fun) when is_function(fun, 0) do
    cond do
      not enabled?() ->
        {:ok, fun.()}

      not HighWire.spawn_engine?() ->
        {:error, :engine_not_owned}

      true ->
        with :ok <- stop_and_free("prune") do
          try do
            result = fun.()

            case start_child() do
              {:ok, _pid} -> {:ok, result}
              {:error, reason} -> {:error, {:restart_failed, reason}}
            end
          catch
            kind, reason ->
              _ = start_child()
              {:error, {:work_failed, {kind, reason}}}
          end
        end
    end
  end

  @doc """
  Take the JS store's identity and history: free the store of anything
  that could still write it, arm the `.importing` marker, wipe the
  partial local state, copy the secret in, and — when the store has a
  flume log — start erlbutt's converter on it. Returns once the import
  is under way; `status/0` then reads `:importing` until the converter
  finishes and the engine spawns.

  Answered from `:import_pending` and `:import_failed` (a retry re-runs
  the whole sequence, which is safe because every step is); `:disabled`
  when this configuration runs no engine at all.
  """
  @spec accept_import() :: :ok | {:error, term()}
  def accept_import, do: import_call(:accept_import, 60_000)

  @doc """
  Skip the import: drop the marker (so the offer is not repeated),
  free the store, and spawn the engine — which mints a fresh identity
  when no secret has been copied yet, or keeps the one an earlier
  attempt already took.
  """
  @spec decline_import() :: :ok | {:error, term()}
  def decline_import, do: import_call(:decline_import, 30_000)

  @doc """
  What is known about the import: the store info detected at boot,
  overlaid with `started_at`, `dots`, `counts` and `error` once one has
  been accepted. `nil` when the sidecar is not running.
  """
  @spec import_info() :: map() | nil
  def import_info do
    case Process.whereis(__MODULE__) do
      nil -> nil
      pid -> GenServer.call(pid, :import_info)
    end
  end

  defp import_call(request, timeout) do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :disabled}
      pid -> GenServer.call(pid, request, timeout)
    end
  end

  # Only an engine this configuration started is ours to stop and write
  # for. The three actions below — network switch, identity switch, and
  # address-book suppression — rewrite the engine's repo and restart it,
  # so on an engine HighWire did not start they answer :engine_not_owned
  # instead of editing a live store out from under its owner.

  @doc """
  Switch the engine to another network profile: stop this sidecar and
  the engine it owns, make sure nothing still holds the muxrpc port,
  write the new network id into the engine's overrides file, and start
  again. Returns once the new sidecar is up; the engine then boots
  asynchronously and `status/0` moves `:starting → :ready`.

  Refuses when the engine is disabled in this configuration, and on an
  engine HighWire did not start, whose repo keeps its own network file.
  Rolls the sidecar back if the old port cannot be freed — a leftover
  engine still holding the store must never run beside its replacement.
  """
  @spec switch_network(Network.selectable()) :: :ok | {:error, term()}
  def switch_network(profile) when profile in [:dev, :mainnet] do
    cond do
      not enabled?() ->
        {:error, :disabled}

      not HighWire.spawn_engine?() ->
        {:error, :engine_not_owned}

      profile == Network.current() ->
        :ok

      true ->
        with :ok <- stop_child(),
             :ok <- ensure_port_free(),
             :ok <- Network.set(profile),
             {:ok, _pid} <- start_child() do
          :ok
        else
          {:error, reason} ->
            _ = start_child()
            {:error, reason}
        end
    end
  end

  @doc """
  Switch the posting identity: stop this sidecar and the engine, make
  sure nothing still holds the muxrpc port, write the new identity's
  keypair into `.ssberl/secret`, and start again — the engine and
  every client then authenticate as the other feed. The store does
  not move; only who you post as changes.

  With the engine disabled the secret is written directly, which is
  all that is needed (same as conn suppression). Unknown or disabled
  identities are refused before anything stops, and a failure after
  the stop rolls back to the previous engine — whose secret is still
  the one in place.

  Refused on an engine HighWire did not start: the secret in its repo
  is that engine's to hold, and changing it here would leave the running
  engine signing as a feed this app no longer presents.
  """
  @spec switch_identity(String.t()) :: :ok | {:error, term()}
  def switch_identity(id) when is_binary(id) do
    cond do
      not HighWire.spawn_engine?() ->
        {:error, :engine_not_owned}

      not enabled?() ->
        Identities.activate(id)

      id == Identities.active_id() ->
        :ok

      true ->
        with :ok <- Identities.ensure_switchable(id),
             :ok <- stop_child(),
             :ok <- ensure_port_free(),
             :ok <- Identities.activate(id),
             {:ok, _pid} <- start_child() do
          :ok
        else
          {:error, reason} ->
            _ = start_child()
            {:error, reason}
        end
    end
  end

  def switch_identity(_id), do: {:error, :unknown_identity}

  @doc """
  Suppress `addrs` in `conn.json` and restart the engine so the change
  takes effect. With the engine disabled the file is written directly,
  which is all that is needed: nothing is holding it in memory.

  With the engine enabled the order matters: it is stopped *first*, then
  the file is written, then it is started again. A live engine holds the
  address book in memory and flushes a dirty `conn_db` over the file, so
  editing while it runs would be a race the edit usually loses. Stopping
  first also means there is no window in which the dialer could read a
  half-written book.

  Refused on an engine HighWire did not start, whose address book is
  that engine's to hold.
  """
  @spec apply_conn_suppression(list(String.t())) ::
          {:ok, integer(), Path.t()} | {:error, term()}
  def apply_conn_suppression(addrs) when is_list(addrs) do
    cond do
      not HighWire.spawn_engine?() ->
        {:error, :engine_not_owned}

      enabled?() ->
        case stop_and_free() do
          :ok -> apply_while_stopped(addrs)
          {:error, reason} -> {:error, {:stop_failed, reason}}
        end

      true ->
        ConnSuppress.apply(addrs)
    end
  end

  defp stop_and_free(label \\ "conn suppression") do
    with :ok <- stop_child(),
         :ok <- ensure_port_free() do
      :ok
    else
      {:error, reason} = error ->
        # Never leave the engine down: bring it back even when the stop
        # half failed, so a busy port is a reported error, not an outage.
        _ = start_child()
        Logger.error("sidecar: #{label} could not stop the engine: #{inspect(reason)}")
        error
    end
  end

  defp apply_while_stopped(addrs) do
    result = ConnSuppress.apply(addrs)

    case start_child() do
      {:ok, _pid} ->
        result

      {:error, reason} ->
        case result do
          {:ok, changed, backup} -> {:error, {:restart_failed, reason, changed, backup}}
          {:error, _} = error -> error
        end
    end
  end

  defp stop_child do
    _ = HighWire.Ble.stop_child()

    case Supervisor.terminate_child(HighWire.Supervisor, __MODULE__) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      other -> other
    end
  end

  defp start_child do
    case Supervisor.start_child(HighWire.Supervisor, child_spec([])) do
      {:ok, _pid} = ok ->
        _ = HighWire.Ble.start_child()
        ok

      {:error, {:already_started, pid}} ->
        _ = HighWire.Ble.start_child()
        {:ok, pid}

      other ->
        other
    end
  end

  # The sidecar process must not start the BLE child itself: BLE reads
  # the engine node and port from this process during init.
  defp ble_ready, do: spawn(&HighWire.Ble.sidecar_ready/0)

  # Free the muxrpc port for the replacement engine. The pidfile engine
  # is ours and always goes; a listener found on the port is only killed
  # when it is an Erlang VM (a foreign process on the port just fails
  # the switch — it is not ours to kill). The store must never see two
  # writers, so a port that stays busy is an error, not a fallback.
  #
  # A graceful stop is not instant: the engine flushes its store and
  # closes its log before the listening socket goes. Wait on the port
  # the engine actually holds — the pidfile names it, and that is not
  # always the configured one — and give it as much room as the
  # shutdown contract gives a stopped sidecar, then some.
  defp ensure_port_free do
    port = engine_port()
    _ = stop_pidfile_engine()
    _ = stop_port_listener(port)

    case await_closed(port, 300) do
      :ok ->
        :ok

      :timeout ->
        Logger.error("sidecar: port #{port} is still held after the engine was stopped")
        {:error, :port_busy}
    end
  end

  # The socket the switch has to wait out: the one the running engine
  # writes into the pidfile, whether it took the configured port or a
  # free one the probe fell back to. A pidfile whose engine is already
  # gone names nothing and the configured port is the one to watch.
  defp engine_port do
    case read_pidfile() do
      %{"port" => port, "os_pid" => pid}
      when is_integer(port) and port > 0 and is_integer(pid) ->
        if os_alive?(pid), do: port, else: config_port()

      _ ->
        config_port()
    end
  end

  defp stop_pidfile_engine do
    case read_pidfile() do
      %{"os_pid" => pid} = leftover when is_integer(pid) ->
        # The pidfile survives the process that wrote it, so its pid can
        # name anything by now. Only ever signal our own engine: a
        # recycled pid would take an innocent process down with it, and
        # a live other HighWire's engine is not ours to stop. A pidfile
        # naming an engine we may not touch is left where its owner can
        # still find it.
        if ours?(leftover), do: stop_engine_at(pid)

      _none ->
        :ok
    end
  end

  defp stop_engine_at(pid) do
    if beam?(to_string(pid)) do
      System.cmd("kill", ["-TERM", to_string(pid)], stderr_to_stdout: true)
    end

    remove_pidfile(pid)
  end

  defp stop_port_listener(port) do
    cmd = ["-nP", "-iTCP:" <> to_string(port), "-sTCP:LISTEN", "-t"]

    case System.cmd("lsof", cmd, stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split()
        |> Enum.filter(&beam?/1)
        |> Enum.each(fn pid ->
          System.cmd("kill", ["-TERM", pid], stderr_to_stdout: true)
        end)

      _ ->
        :ok
    end
  rescue
    # No lsof on this system: skip the sweep. await_closed/2 below is
    # the backstop either way — a port that stays held fails the caller
    # with :port_busy rather than starting a second writer.
    ErlangError -> :ok
  end

  defp beam?(pid) do
    case System.cmd("ps", ["-p", pid, "-o", "comm="], stderr_to_stdout: true) do
      {comm, 0} -> comm =~ "beam" or comm =~ "/erl"
      _ -> false
    end
  end

  defp await_closed(_port, 0), do: :timeout

  defp await_closed(port, tries) do
    if tcp_open?(port) do
      Process.sleep(100)
      await_closed(port, tries - 1)
    else
      :ok
    end
  end

  defp config_port, do: Keyword.get(config(), :port, 8899)

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)

    state = %{
      status: :disabled,
      listen_port: nil,
      os_port: nil,
      os_pid: nil,
      engine_node: nil,
      buf: "",
      attempts: 0,
      health: 0,
      import: nil,
      import_port: nil,
      import_pid: nil,
      import_buf: "",
      spawn: HighWire.spawn_engine?()
    }

    if enabled?(), do: boot(state), else: {:ok, state}
  end

  # The app's own repo: HighWire owns the engine, seeds the network file
  # and the identity registry, and offers a first-run import.
  defp boot(%{spawn: true} = state) do
    # Seed overrides.cfg from the startup default before the probe or
    # the spawn reads it, so a fresh install boots engine and clients
    # on the same network.
    _ = Network.ensure_default()

    # Catch the identity registry up to whatever is running (a
    # predating install's secret, an engine-minted one) before any
    # page's rail asks it who is active.
    _ = Identities.ensure_boot()

    case Import.detect() do
      {:ok, info} ->
        # Nothing spawns until the offer is answered: the engine must
        # not mint an identity (or open the store) that the import is
        # about to replace. Any leftover engine from a previous run
        # goes now — it would hold the very store prepare/0 wipes.
        _ = stop_pidfile_engine()
        Logger.info("sidecar: JS store found for #{info.id} — waiting on /import")
        {:ok, %{state | status: :import_pending, import: info}}

      :none ->
        # A home with no secret is about to have one minted: this
        # identity has never been on the network, so the welcome page
        # is what introduces it to a pub. An install that already holds
        # a secret — every upgraded one — writes nothing and sees no
        # change.
        _ = if not File.regular?(Import.local_secret()), do: FirstRun.mark()
        send(self(), :spawn_node)
        {:ok, %{state | status: :starting}}
    end
  end

  # An SSB home named from outside belongs to the engine already writing
  # it. Nothing here seeds into it or starts a second writer: the engine
  # is dialed where it runs, and a home with no engine answering simply
  # waits for one.
  defp boot(%{spawn: false} = state) do
    _ = Identities.ensure_boot()
    Logger.info("sidecar: engine home #{HighWire.ssb_home()} is not ours — attaching only")
    send(self(), :spawn_node)
    {:ok, %{state | status: :starting}}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call(:port, _from, state), do: {:reply, state.listen_port || config_port(), state}

  def handle_call(:engine_node, _from, state), do: {:reply, state.engine_node, state}

  def handle_call(:import_info, _from, state), do: {:reply, state.import, state}

  def handle_call(:accept_import, _from, state)
      when state.status in [:import_pending, :import_failed] do
    # One feed, one writer: a leftover engine (or an import orphaned by
    # an earlier crash) must be gone before anything under .ssberl is
    # touched. Same store discipline as a network switch.
    with :ok <- ensure_port_free(),
         :ok <- Import.prepare() do
      start_import(state)
    else
      {:error, reason} ->
        message = describe_error(reason)
        Logger.error("sidecar: import refused: #{message}")

        {:reply, {:error, reason},
         %{state | status: :import_failed, import: fail(state, message)}}
    end
  end

  def handle_call(:accept_import, _from, state),
    do: {:reply, {:error, state.status}, state}

  def handle_call(:decline_import, _from, state)
      when state.status in [:import_pending, :import_failed, :importing] do
    # The offer must not come back: drop the marker before anything
    # else, so a crash between here and the spawn still means "fresh".
    _ = Import.clear_marker()
    # Starting fresh means an identity no pub knows. The welcome page
    # says what that costs and offers the invite that fixes it.
    _ = FirstRun.mark()
    _ = ensure_port_free()
    send(self(), :spawn_node)

    {:reply, :ok,
     %{state | status: :starting, import: nil, import_port: nil, import_pid: nil, import_buf: ""}}
  end

  def handle_call(:decline_import, _from, state),
    do: {:reply, {:error, state.status}, state}

  # The clean copy of the JS log is ready (or could not be built).
  def handle_info({:log_staged, {:ok, staged, records}}, state) do
    Logger.info("sidecar: prepared #{records} records from the JS log")
    {:reply, _reply, state} = do_import(state, staged)
    # The exact number of records the converter will read: the progress
    # page's denominator, so its bar is a count rather than a guess.
    {:noreply, %{state | import: Map.put(state.import || %{}, :total, records)}}
  end

  def handle_info({:log_staged, {:error, reason}}, state) do
    Logger.warning(
      "sidecar: could not prepare the JS log (#{inspect(reason)}); converting it as it is"
    )

    {:reply, _reply, state} =
      case Import.log_path() do
        nil ->
          _ = Import.clear_marker()
          send(self(), :spawn_node)
          {:reply, :ok, %{state | status: :starting, import: nil}}

        log ->
          do_import(state, log)
      end

    {:noreply, state}
  end

  @impl true
  def handle_info(:spawn_node, state) do
    parent = self()

    spawn(fn ->
      # Client.start_link links to us; a refused connect crashes the
      # client during init and would take this probe down with it.
      Process.flag(:trap_exit, true)
      send(parent, {:probe_result, probe(state.spawn)})
    end)

    {:noreply, %{state | status: :starting}}
  end

  # A probe that started before our own spawn can only finish after the
  # new engine answers. Attaching to it now would drop the port of the
  # engine we own — no exit_status would follow, and os_pid would be
  # lost on shutdown. The engine we spawned is the one to keep.
  def handle_info({:probe_result, {:attach, _port, _owner}}, %{os_port: os_port} = state)
      when is_port(os_port) do
    {:noreply, state}
  end

  def handle_info({:probe_result, {:attach, port, owner}}, state) do
    Logger.info("sidecar: attached to existing erlbutt on 127.0.0.1:#{port}")
    park_dialer()

    # Take ownership when the pidfile names this engine: terminate/2
    # kills state.os_pid, so an attached leftover we spawned earlier is
    # stopped on shutdown instead of living on forever. No node comes
    # with it: an engine found this way was not named or cookied by
    # this spawn, so the erpc path is not available beside it.
    state = %{
      state
      | status: :ready,
        listen_port: port,
        os_pid: owner,
        engine_node: nil,
        attempts: 0
    }

    ble_ready()
    {:noreply, schedule_health_check(state)}
  end

  # Likewise, a stale spawn result must not stack a second engine beside
  # the one already starting or ready.
  def handle_info({:probe_result, {:spawn, _mode}}, %{os_port: os_port} = state)
      when is_port(os_port) do
    {:noreply, state}
  end

  def handle_info({:probe_result, {:spawn, _mode}}, %{status: :ready} = state) do
    {:noreply, state}
  end

  # Attach-only and nothing at the address yet: the other writer is not
  # up. Keep dialing on the retry schedule; start nothing.
  def handle_info({:probe_result, :absent}, state) do
    {:noreply, retry(state, :debug)}
  end

  def handle_info({:probe_result, {:spawn, mode}}, state) do
    port = if mode == :busy, do: free_port(), else: config_port()

    if port != config_port() do
      Logger.warning(
        "sidecar: port #{config_port()} is held by another process; spawning on #{port}"
      )
    end

    {:noreply, do_spawn(%{state | listen_port: port})}
  end

  def handle_info({port, {:data, data}}, %{os_port: port} = state) when is_port(port) do
    lines = String.split(state.buf <> data, "\n")
    {complete, buf} = Enum.split(lines, -1)

    state =
      Enum.reduce(complete, %{state | buf: hd(buf)}, fn line, st ->
        case String.trim(line) do
          "HW_SIDECAR_READY" ->
            Logger.info("sidecar: erlbutt ready on 127.0.0.1:#{st.listen_port}")
            park_dialer()
            if st.engine_node, do: connect_engine(st.engine_node)
            schedule_hopeless_sweep(st)
            ble_ready()
            %{st | status: :ready, attempts: 0}

          # Logged by the spawn's -eval: net_kernel refused to start in
          # the engine. The engine is up regardless, so this is a
          # warning and a muxrpc-only life for it, not a failed boot.
          "HW_SIDECAR_DIST" <> detail ->
            Logger.warning("erlbutt engine distribution did not start:#{detail}")
            st

          "HW_SIDECAR_FAIL" <> detail ->
            Logger.error("erlbutt sidecar failed to boot:#{detail}")
            retry(st)

          "" ->
            st

          other ->
            Logger.debug("[erlbutt] #{other}")
            st
        end
      end)

    {:noreply, %{state | buf: List.last(buf)}}
  end

  def handle_info({port, {:exit_status, code}}, %{os_port: port} = state) when is_port(port) do
    Logger.warning("erlbutt sidecar exited (status #{code})")
    HighWire.Ble.refresh_engine()

    {:noreply, retry(%{state | os_port: nil, os_pid: nil, engine_node: nil})}
  end

  # The engine node was reached (or refused) once, off the spawn's
  # READY. Reaching it is not needed to keep it: erpc reconnects per
  # call, and a node that cannot be reached at all answers :no_engine
  # there, so the only thing owed here is the log line.
  def handle_info({:engine_node_connected, node, true}, %{engine_node: node} = state) do
    Logger.info("sidecar: engine node #{node} connected")
    {:noreply, state}
  end

  def handle_info({:engine_node_connected, node, _}, %{engine_node: node} = state) do
    Logger.warning("sidecar: engine node #{node} did not connect; engine calls stay on muxrpc")

    {:noreply, state}
  end

  def handle_info({:engine_node_connected, _node, _}, state), do: {:noreply, state}

  # An attached engine has no port here to report its exit, so readiness
  # is only as current as this check. The token makes a timer left over
  # from an earlier attachment a no-op instead of a second polling loop.
  def handle_info({:check_attached, token}, %{health: token, os_port: nil} = state)
      when state.status == :ready do
    if attached_alive?(state) do
      {:noreply, schedule_health_check(state)}
    else
      Logger.warning(
        "sidecar: attached erlbutt on 127.0.0.1:#{state.listen_port} is gone; re-probing"
      )

      {:noreply, retry(%{state | os_pid: nil})}
    end
  end

  def handle_info({:check_attached, _token}, state), do: {:noreply, state}

  # -- import port --------------------------------------------------------
  # A second OS process, only while a conversion runs: it binds no
  # configured port (0), logs to its own file, and holds the pidfile so
  # a crashed HighWire cannot leave a writer behind unnoticed.

  def handle_info({port, {:data, data}}, %{import_port: port} = state) when is_port(port) do
    lines = String.split(state.import_buf <> data, "\n")
    {complete, buf} = Enum.split(lines, -1)

    state =
      Enum.reduce(complete, %{state | import_buf: List.last(buf)}, fn line, st ->
        st |> count_dots(line) |> import_line(line)
      end)

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{import_port: port} = state)
      when is_port(port) do
    state = %{state | import_buf: "", import_port: nil}
    import = state.import || %{}
    done? = Map.get(import, :done?, false) and code == 0
    remove_pidfile(state.import_pid)

    if done? do
      Logger.info("sidecar: import finished; starting the engine")
      _ = Import.clear_marker()
      _ = Import.cleanup_staged()
      send(self(), :spawn_node)
      {:noreply, %{state | status: :starting, import_pid: nil, import: nil}}
    else
      error =
        Map.get(import, :error) || "the importer stopped before it finished (status #{code})"

      Logger.error("sidecar: import failed: #{error}")
      _ = Import.cleanup_staged()
      {:noreply, %{state | status: :import_failed, import_pid: nil, import: fail(state, error)}}
    end
  end

  # The engine is up with a node we can reach. Read the dial ledger now
  # and drop addresses that never completed a handshake. The work runs
  # in its own process: applying the change stops and restarts this
  # sidecar, so this process must not wait on it.
  def handle_info(:sweep_hopeless, %{status: :ready, spawn: true, engine_node: node} = state)
      when is_atom(node) and node != nil do
    spawn(fn -> sweep_hopeless(node) end)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_integer(state.os_pid) and beam?(to_string(state.os_pid)) do
      System.cmd("kill", ["-TERM", to_string(state.os_pid)], stderr_to_stdout: true)
    end

    if is_integer(state.os_pid), do: remove_pidfile(state.os_pid)

    # An import orphan is just as dangerous as an engine: it writes the
    # store HighWire is about to reopen.
    if is_integer(state.import_pid) and beam?(to_string(state.import_pid)) do
      System.cmd("kill", ["-TERM", to_string(state.import_pid)], stderr_to_stdout: true)
    end

    if is_integer(state.import_pid), do: remove_pidfile(state.import_pid)

    :ok
  end

  # -- probing -----------------------------------------------------------

  # {:attach, port, owner} — a HighWire erlbutt (or our own leftover)
  # answers SHS+whoami with the local keypair; owner is that engine's
  # os pid when the live pidfile names this very port (it is ours and a
  # shutdown must stop it), nil for a foreign engine. {:spawn, :free |
  # :busy} — the configured port's disposition for a fresh spawn.
  # :absent — nothing answers and nothing is ours to start.
  defp probe(allow_spawn) do
    cfg = config_port()
    leftover = read_pidfile()
    candidates = Enum.uniq([cfg | leftover_ports(allow_spawn, leftover)])

    case Enum.find(candidates, &muxrpc_ok?/1) do
      nil -> unclaimed(allow_spawn, cfg)
      port -> {:attach, port, if(allow_spawn, do: owner_pid(port, leftover))}
    end
  end

  # A pidfile engine is only looked for when this sidecar may hold one:
  # with the engine off its hands, that port is not ours to dial home.
  defp leftover_ports(true, %{"os_pid" => pid, "port" => port}) when is_integer(port) do
    if os_alive?(pid), do: [port], else: []
  end

  defp leftover_ports(_allow_spawn, _leftover), do: []

  defp unclaimed(false, _cfg), do: :absent

  defp unclaimed(true, cfg) when is_integer(cfg) do
    if tcp_open?(cfg), do: {:spawn, :busy}, else: {:spawn, :free}
  end

  @doc false
  def owner_pid(port, leftover) do
    case leftover do
      %{"os_pid" => pid, "port" => ^port} when is_integer(pid) ->
        if os_alive?(pid) and ours?(leftover), do: pid, else: nil

      _ ->
        nil
    end
  end

  # The pidfile is shared by every HighWire pointed at this home: the
  # app, a second dev server, a script. It answers "which engine is
  # here" for all of them, but it only says an engine is OURS when the
  # VM that spawned it is this one — or is gone, which is the leftover
  # a crash leaves behind. Taking a live process's engine on the
  # strength of a shared file is how quitting the app used to stop the
  # engine a dev server was reading its feed from: the ports matched,
  # so the pid looked owned, and terminate/2 stopped it.
  defp ours?(leftover) do
    case Map.get(leftover, "by") do
      by when is_binary(by) ->
        case Integer.parse(by) do
          {spawner, ""} -> spawner == me() or not os_alive?(spawner)
          _ -> true
        end

      # A pidfile from before `by` was written: the old rule, so a
      # leftover from an earlier build can still be reaped.
      _ ->
        true
    end
  end

  defp me, do: System.pid() |> String.to_integer()

  defp muxrpc_ok?(port) do
    secret = Path.join(HighWire.ssb_dir(), "secret")

    with true <- File.exists?(secret),
         {:ok, client} <-
           Client.start_link(
             port: port,
             remote_pk: Keys.load!(secret).public,
             net_id: Base.decode64!(net_id()),
             keys: Keys.load!(secret)
           ) do
      ok =
        try do
          match?({:ok, _}, Client.call(client, ["whoami"], [], 3_000))
        catch
          _, _ -> false
        end

      _ =
        try do
          Client.stop(client)
        catch
          _, _ -> :ok
        end

      ok
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp tcp_open?(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 400) do
      {:ok, sock} ->
        _ = :gen_tcp.close(sock)
        true

      {:error, _} ->
        false
    end
  end

  defp free_port do
    {:ok, l} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, p} = :inet.port(l)
    :ok = :gen_tcp.close(l)
    p
  end

  defp os_alive?(pid) when is_integer(pid) do
    match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))
  end

  defp os_alive?(_), do: false

  # -- dialer --------------------------------------------------------------

  # Network connectivity is the last thing the client does, never
  # something a boot starts on its own: erlbutt ships the peer dialer
  # off, and the persisted setting can still say on (an earlier build
  # turned it on for every profile). A boot that left it on kept an idle
  # client dialing its whole conn_db — hundreds of second-long
  # handshakes for content nobody asked for — so a home nobody has chosen
  # for parks it, and the Network page's switch is what turns it on.
  #
  # The park is one-time per home. The engine persists the reader's
  # choice in overrides.cfg, so parking on every boot would erase that
  # choice on each launch and engine restart, leaving the reader to turn
  # dialing back on by hand. A marker in the app home records the one
  # park: it is this client's own note, not something the engine reads.
  #
  # Best-effort owner RPC fired once the engine answers: an upstream
  # build without the admin dialer API must not crash the sidecar (log at
  # debug instead), and a slow or wedged engine must not stall the
  # readiness transition. The one-shot SHS dance lives in
  # HighWire.SSB.Admin, shared with the Network page's dialer controls.
  defp park_dialer do
    unless File.exists?(dialer_parked_path()), do: spawn(&disable_dialer_once/0)
  end

  defp disable_dialer_once do
    case Admin.dialer_disable() do
      {:ok, _} ->
        _ = File.touch(dialer_parked_path())
        Logger.info("sidecar: peer dialer parked")

      other ->
        Logger.debug("sidecar: dialer disable skipped: #{inspect(other)}")
    end
  end

  @doc false
  def dialer_parked_path, do: Path.join(HighWire.home_dir(), ".dialer-parked")

  # The one automatic suppression: when the engine comes up, take
  # addresses that failed every dial out of the rotation. Only a running
  # engine that HighWire owns has a node to ask; an attached engine, an
  # engine with no distribution, or one whose store has no ledger yet
  # leaves the book alone.
  defp schedule_hopeless_sweep(%{spawn: true, engine_node: node})
       when is_atom(node) and node != nil do
    Process.send_after(self(), :sweep_hopeless, @sweep_delay_ms)
  end

  defp schedule_hopeless_sweep(_state), do: :ok

  defp sweep_hopeless(engine_node) do
    with rows when is_list(rows) <- ledger_rows(engine_node),
         [_ | _] = addrs <- ConnSuppress.hopeless_from_ledger(ConnSuppress.book_peers(), rows) do
      case apply_conn_suppression(addrs) do
        {:ok, changed, _backup} ->
          Logger.info(
            "sidecar: suppressed #{changed} peer address(es) that never completed a handshake"
          )

        other ->
          Logger.warning("sidecar: automatic suppression failed: #{inspect(other)}")
      end
    end
  end

  defp ledger_rows(engine_node) do
    case :erpc.call(engine_node, :ssb_store, :q, [ConnSuppress.ledger_sql()], 5_000) do
      rows when is_list(rows) -> rows
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp retry(state, level \\ :info) do
    attempts = state.attempts + 1
    delay = min(7_000 * attempts, 61_000)
    Process.send_after(self(), :spawn_node, delay)

    Logger.log(
      level,
      "sidecar: retrying spawn/attach in #{div(delay, 1_000)}s (attempt #{attempts})"
    )

    %{state | status: :starting, attempts: attempts}
  end

  defp schedule_health_check(state) do
    token = state.health + 1
    Process.send_after(self(), {:check_attached, token}, @health_check_ms)
    %{state | health: token}
  end

  # A recorded pid is the precise signal: an engine whose port stopped
  # answering but whose VM is alive is wedged, not gone, and spawning
  # beside it would put two writers on the store. A foreign engine has
  # no pid to us, so the open port is all there is to watch.
  defp attached_alive?(%{os_pid: pid}) when is_integer(pid), do: os_alive?(pid)
  defp attached_alive?(%{listen_port: port}) when is_integer(port), do: tcp_open?(port)
  defp attached_alive?(_state), do: false

  # -- spawning ----------------------------------------------------------

  # A prod-profile erlbutt release ships its own ERTS; prefer it so the
  # packaged app needs no system Erlang at all (a Finder launch has
  # almost no PATH). The default profile has no erts dir, so dev falls
  # back to whatever `erl` is on PATH, as before.
  defp engine_erl(rel) do
    case Path.wildcard(Path.join(rel, "erts-*/bin/erl")) ++
           Path.wildcard(Path.join(rel, "erts-*/bin/erl.exe")) do
      [erl | _] -> erl
      [] -> System.find_executable("erl")
    end
  end

  # A bundled-erts launch has no default boot file under <rel>/bin (the
  # release ships it under releases/<vsn>/), so a bare `erl` dies with
  # 'cannot get bootfile' before -eval ever runs. Point at the release's
  # start_clean the same way bin/ssb does — minus the .boot extension,
  # which erlexec appends itself. PATH erl keeps its own default boot:
  # its ROOTDIR is the OTP install, which is not where this release's
  # boot script points.
  defp boot_args(rel) do
    if Path.wildcard(Path.join(rel, "erts-*")) != [] do
      case Path.wildcard(Path.join(rel, "releases/*/start_clean.boot")) do
        [bootfile | _] -> ["-boot", String.trim_trailing(bootfile, ".boot")]
        [] -> []
      end
    else
      []
    end
  end

  defp do_spawn(state) do
    rel = Keyword.get(config(), :erlbutt_rel, "")
    home = HighWire.home_dir()
    ssb_home = HighWire.ssb_home()

    with true <- File.dir?(rel),
         erl when not is_nil(erl) <- engine_erl(rel) do
      File.mkdir_p!(home)
      File.mkdir_p!(ssb_home)
      config_path = Path.join(home, "erlbutt")
      File.write!(config_path <> ".config", sys_config(ssb_home, state.listen_port))

      ebin =
        Path.wildcard(Path.join(rel, "lib/*/ebin"))
        |> Enum.flat_map(&["-pa", &1])

      # Name the engine and hand it our cookie, so its node can be
      # reached with erpc. Distribution is best-effort: if this VM
      # cannot start it, the spawn carries no -eval for it and the
      # engine keeps its muxrpc-only life.
      {engine_node, cookie} =
        case ensure_dist() do
          {:ok, cookie} -> {new_engine_node(), cookie}
          :error -> {nil, nil}
        end

      eval = dist_eval(engine_node, cookie) <> apps_eval()

      # The engine's distribution listens on loopback only: it is a
      # local IPC channel, and the cookie that guards it should never
      # be the only thing between the network and the engine's node.
      args =
        ["-noshell"] ++
          boot_args(rel) ++
          ebin ++
          [
            "-config",
            config_path,
            "-kernel",
            "inet_dist_use_interface",
            "{127,0,0,1}",
            "-eval",
            eval
          ]

      os_port =
        Port.open({:spawn_executable, erl}, [
          :binary,
          :exit_status,
          {:cd, rel},
          {:env, [{~c"ERL_EPMD_ADDRESS", ~c"127.0.0.1"}]},
          {:args, args}
        ])

      os_pid =
        case :erlang.port_info(os_port, :os_pid) do
          {:os_pid, pid} -> pid
          _ -> nil
        end

      write_pidfile(state.listen_port, os_pid)
      Logger.info("sidecar: spawned erlbutt on port #{state.listen_port} (#{rel})")

      %{
        state
        | status: :starting,
          os_port: os_port,
          os_pid: os_pid,
          engine_node: engine_node,
          buf: ""
      }
    else
      false ->
        Logger.error("sidecar: erlbutt release not found at #{inspect(rel)}")
        retry(%{state | status: :down})

      nil ->
        Logger.error("sidecar: no bundled erts in #{inspect(rel)} and no `erl` on PATH")
        retry(%{state | status: :down})
    end
  end

  # -- distribution ------------------------------------------------------
  # Both nodes live on loopback and share this VM's cookie, so the
  # engine's node trusts nobody but us. Restricted to the loopback
  # interface on both halves: distribution is a local IPC channel here,
  # not something the network should be able to reach.

  # Bring this VM up as a distributed node so spawned engines can be
  # reached with erpc. Runs once per node lifetime; an already-distributed
  # VM (started with --name/--sname) just keeps its name and cookie.
  # Never fatal: an error answers :error and the spawn goes out without
  # a node to name, exactly as it did before this existed.
  defp ensure_dist do
    if Node.alive?() do
      {:ok, shared_cookie()}
    else
      _ = :os.putenv(~c"ERL_EPMD_ADDRESS", ~c"127.0.0.1")
      _ = Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})
      name = :"highwire_#{System.pid()}_#{:erlang.unique_integer([:positive])}@127.0.0.1"

      with :ok <- ensure_epmd(),
           {:ok, _pid} <- Node.start(name, :longnames) do
        {:ok, shared_cookie()}
      else
        {:error, reason} ->
          Logger.warning(
            "sidecar: distribution not started (#{inspect(reason)}); " <>
              "engine calls stay on muxrpc"
          )

          :error
      end
    end
  end

  # A node brought up at runtime gets no epmd of its own: the `erl`
  # script starts one only for -sname/-name at boot, so registering
  # with none running is a refused connect. Start one when there is
  # none — from the same ERTS this VM runs on, since a packaged app's
  # PATH has no epmd in it — and wait for its socket, because -daemon
  # returns before the listener is up and net_kernel would otherwise
  # race it. An epmd already listening (this machine's, or one an
  # earlier engine started) is simply used.
  defp ensure_epmd do
    if epmd_listening?() do
      :ok
    else
      _ = System.cmd(epmd_executable(), ["-daemon"], stderr_to_stdout: true)
      await_epmd(40)
    end
  end

  defp epmd_listening? do
    match?({:ok, _sock}, :gen_tcp.connect(~c"127.0.0.1", 4369, [:binary, active: false], 400))
  end

  defp await_epmd(0), do: :ok

  defp await_epmd(tries) do
    if epmd_listening?() do
      :ok
    else
      Process.sleep(50)
      await_epmd(tries - 1)
    end
  end

  defp epmd_executable do
    root = List.to_string(:code.root_dir())

    case Path.wildcard(Path.join([root, "erts-*/bin", "epmd"])) ++
           Path.wildcard(Path.join([root, "erts-*/bin", "epmd.exe"])) do
      [epmd | _] -> epmd
      [] -> System.find_executable("epmd") || "epmd"
    end
  end

  # The cookie both nodes present to each other. A node that just
  # started distribution has one already — read from the cookie file by
  # the auth server — so this only mints one when there is none, which
  # on a fresh machine with no ~/.erlang.cookie is exactly once.
  defp shared_cookie do
    case Node.get_cookie() do
      :nocookie ->
        cookie = :"hw_#{Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)}"
        true = Node.set_cookie(node(), cookie)
        cookie

      cookie ->
        cookie
    end
  end

  # A fresh name per spawn: a restarted engine reusing its old name
  # would have the new one mistaken for the dead one by epmd until the
  # old registration aged out.
  defp new_engine_node do
    :"ssb_#{System.pid()}_#{:erlang.unique_integer([:positive])}@127.0.0.1"
  end

  # Prepended to the engine's -eval: start distribution, present our
  # cookie, and keep going either way. A net_kernel failure prints a
  # line the sidecar logs as a warning and the engine boots exactly as
  # it would have without this — the erpc path degrades, the engine
  # does not.
  defp dist_eval(nil, _cookie), do: ""

  defp dist_eval(engine_node, cookie) do
    "case catch net_kernel:start([#{erl_atom(engine_node)},longnames]) of " <>
      "{ok,_} -> erlang:set_cookie(node(),#{erl_atom(cookie)}); " <>
      "Err -> io:format(\"HW_SIDECAR_DIST ~p~n\",[Err]) end, "
  end

  defp apps_eval do
    "case catch lists:foreach(fun(A) -> {ok,_} = application:ensure_all_started(A) " <>
      "end, [ssb, admin, silkpurse, ssb_conv]) of " <>
      "ok -> io:format(\"HW_SIDECAR_READY~n\"); " <>
      "Other -> io:format(\"HW_SIDECAR_FAIL ~p~n\",[Other]) end, timer:sleep(infinity)."
  end

  # An atom as Erlang source: quoted, with the two characters a quoted
  # atom needs escaped. Node names and cookies are plain, but this is
  # the one place a value becomes code, so it does not get to assume
  # that forever.
  defp erl_atom(atom) do
    escaped =
      atom
      |> Atom.to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("'", "\\'")

    "'" <> escaped <> "'"
  end

  # Reach the engine's node once it is up. Off the spawn's READY, in a
  # throwaway process: a connect that would raise or block must not
  # hold the sidecar, and the answer only owes the log line — erpc
  # reconnects per call, so nothing else depends on this one.
  defp connect_engine(node) do
    sidecar = self()

    spawn(fn ->
      result =
        try do
          Node.connect(node)
        catch
          _, _ -> false
        end

      send(sidecar, {:engine_node_connected, node, result})
    end)
  end

  # The log stays in the app home either way, so an engine repo kept
  # elsewhere does not scatter its log there too.
  @doc false
  def sys_config(ssb_home, port) do
    home = HighWire.home_dir()

    """
    [{kernel,
      [{logger,
        [{handler, default, logger_std_h,
          \#{level => info,
            formatter => {logger_formatter, \#{depth => 64}},
            config => \#{type => {file, "#{home}/erlbutt.log"},
                        max_no_bytes => 52428800,
                        max_no_files => 3,
                        compress_on_rotate => true}}}]}]},
     {ssb, [{ssb_log_level, info},
            {ssb_home, "#{ssb_home}"},
            {port, #{port}}]}].
    """
  end

  # -- importing ----------------------------------------------------------

  # Kick off the one-shot conversion. Two shapes: with a flume log, a
  # second erlbutt converts it and stops itself; without one (identity
  # only), the copy Import.prepare/0 already made was the whole import
  # and the engine can start now.
  defp start_import(state) do
    case Import.log_path() do
      nil ->
        _ = Import.clear_marker()
        send(self(), :spawn_node)
        {:reply, :ok, %{state | status: :starting, import: nil}}

      log ->
        # Rewriting a long log takes long enough that doing it inline
        # would stall every page; it runs in its own process and the
        # conversion starts when the clean copy lands.
        sidecar = self()
        _ = Task.start(fn -> send(sidecar, {:log_staged, Import.stage_log(log)}) end)
        Logger.info("sidecar: preparing the JS log for conversion")

        {:reply, :ok,
         %{
           state
           | status: :importing,
             # The detected store's facts stay: the page reports the log's
             # size while the copy is made and the identity at the end.
             import:
               Map.merge(state.import || %{}, %{
                 staged: true,
                 dots: 0,
                 tail: "",
                 done?: false,
                 started_at: System.system_time(:second)
               })
         }}
    end
  end

  defp do_import(state, log) do
    rel = Keyword.get(config(), :erlbutt_rel, "")
    home = HighWire.home_dir()

    cond do
      not File.dir?(rel) ->
        import_error(
          state,
          :no_release,
          "the Secure Scuttlebutt service is not installed (#{rel})"
        )

      is_nil(engine_erl(rel)) ->
        import_error(state, :no_erl, "no Erlang runtime is available to the importer")

      true ->
        open_import_port(state, rel, home, Path.dirname(log))
    end
  end

  defp open_import_port(state, rel, home, flume) do
    config_path = Path.join(home, "erlbutt-import")
    File.mkdir_p!(home)
    File.mkdir_p!(HighWire.ssb_home())
    File.write!(config_path <> ".config", import_sys_config(HighWire.ssb_home()))

    ebin =
      Path.wildcard(Path.join(rel, "lib/*/ebin"))
      |> Enum.flat_map(&["-pa", &1])

    args =
      ["-noshell"] ++ boot_args(rel) ++ ebin ++ ["-config", config_path, "-eval", import_eval()]

    # The port's cwd is the flume directory, because that is where
    # converter:convert/4 resolves its log argument from — and the
    # crash dump is pointed back at HighWire's home so a dying importer
    # never writes into the old client's store.
    os_port =
      Port.open({:spawn_executable, engine_erl(rel)}, [
        :binary,
        :exit_status,
        {:cd, flume},
        {:args, args},
        {:env, [{~c"ERL_CRASH_DUMP", String.to_charlist(Path.join(home, "erlbutt-import.dump"))}]}
      ])

    os_pid =
      case :erlang.port_info(os_port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    write_pidfile(0, os_pid)

    import =
      Map.merge(state.import || %{}, %{
        started_at: System.system_time(:second),
        dots: 0,
        done?: false
      })

    Logger.info("sidecar: importing the JS store from #{flume}")

    {:reply, :ok,
     %{
       state
       | status: :importing,
         import_port: os_port,
         import_pid: os_pid,
         import_buf: "",
         import: import
     }}
  end

  defp import_error(state, reason, message) do
    Logger.error("sidecar: #{message}")
    {:reply, {:error, reason}, %{state | status: :import_failed, import: fail(state, message)}}
  end

  defp fail(state, message) do
    Map.merge(state.import || %{}, %{error: message})
  end

  # What the failed-import screen will show the user: prepare/0's
  # reasons in words, POSIX atoms as they stand, anything else as-is.
  defp describe_error(:no_js_secret), do: "the old client's secret is gone"
  defp describe_error(:enoent), do: "could not copy the secret out of the old client"
  defp describe_error(:port_busy), do: "the service did not stop in time. Try again."

  defp describe_error({path, reason}) when is_binary(path),
    do: "could not clear #{Path.basename(path)} (#{reason})"

  defp describe_error(reason) when is_binary(reason), do: reason
  defp describe_error(reason), do: inspect(reason)

  # The converter's progress: one "." per 5000 messages, printed with no
  # line of its own, so it piles up in front of whatever comes next.
  # Count only the part of a line that precedes a marker — the markers'
  # own payloads (ids ending in .ed25519) are not progress.
  defp count_dots(state, line) do
    head =
      case :binary.match(line, "HW_SIDECAR_IMPORT") do
        :nomatch -> line
        {idx, _len} -> binary_part(line, 0, idx)
      end

    case length(:binary.matches(head, ".")) do
      0 -> state
      dots -> update_in(state.import.dots, &((&1 || 0) + dots))
    end
  end

  defp import_line(state, line) do
    trimmed = String.trim(line)

    cond do
      String.starts_with?(trimmed, "HW_SIDECAR_IMPORT_BEGIN") ->
        Logger.info("sidecar: the importer is running")
        state

      String.starts_with?(trimmed, "HW_SIDECAR_IMPORT_DONE") ->
        put_in(state.import.done?, true)

      String.starts_with?(trimmed, "HW_SIDECAR_IMPORT_FAIL") ->
        detail = String.replace_prefix(trimmed, "HW_SIDECAR_IMPORT_FAIL ", "")
        put_in(state.import.error, detail)

      String.starts_with?(trimmed, "HW_SIDECAR_IMPORT_COUNTS") ->
        put_in(state.import.counts, counts(trimmed))

      trimmed == "" or Regex.match?(~r/^\.+$/, trimmed) ->
        state

      true ->
        Logger.debug("[erlbutt-import] #{trimmed}")
        put_in(state.import.tail, trimmed)
    end
  end

  # "…COUNTS [{feeds,12},{messages,345}]" → %{feeds: 12, messages: 345}
  defp counts(line) do
    case Regex.run(~r/feeds,(\d+).*messages,(\d+)/, line) do
      [_, feeds, messages] ->
        %{feeds: String.to_integer(feeds), messages: String.to_integer(messages)}

      _ ->
        nil
    end
  end

  # One node, one job: start the engine with the dialer off (its first
  # poll is 5 s away, and this node never talks to anybody), pause the
  # views the way erlbutt's own conversion doc prescribes, convert every
  # feed out of the flume log, report, stop. Only `ok` from
  # converter:convert/4 counts as success — `done` means the log was
  # not there, and any other value (or a crash) is a failure. The next
  # engine boot rebuilds the views from the store, so ingest stays
  # paused and is never resumed here.
  defp import_eval do
    """
    case (catch begin
      {ok, _} = application:ensure_all_started(ssb),
      ok = peer_dialer:apply_enabled(false),
      io:format("HW_SIDECAR_IMPORT_BEGIN~n"),
      {ok, _} = view_manager:pause_ingest(),
      Src = application:get_env(ssb, import_blob_src, none),
      Res = converter:convert("log.offset", 200, [all], Src),
      Counts = [V || {K, V} <- get(), is_binary(K), is_integer(V)],
      io:format("HW_SIDECAR_IMPORT_COUNTS ~0p~n",
                [[{feeds, length(Counts)}, {messages, lists:sum(Counts)}]]),
      Res
    end) of
      ok -> io:format("HW_SIDECAR_IMPORT_DONE~n");
      Bad -> io:format("HW_SIDECAR_IMPORT_FAIL ~0p~n", [Bad])
    end,
    init:stop().
    """
  end

  # The engine's own config file, for this process only: the logger
  # goes to a separate file, the port is 0 (no inbound during an
  # import), and the JS blob store rides in as an app env the eval
  # hands to the converter — a path never has to be quoted into the
  # eval itself.
  @doc false
  def import_sys_config(ssb_home) do
    home = HighWire.home_dir()

    """
    [{kernel,
      [{logger,
        [{handler, default, logger_std_h,
          \#{level => info,
            formatter => {logger_formatter, \#{depth => 64}},
            config => \#{type => {file, "#{home}/erlbutt-import.log"},
                        max_no_bytes => 52428800,
                        max_no_files => 3,
                        compress_on_rotate => true}}}]}]},
     {ssb, [{ssb_log_level, info},
            {ssb_home, "#{ssb_home}"},
            {import_blob_src, #{blob_src_term()}},
            {port, 0}]}].
    """
  end

  defp blob_src_term do
    case Import.blobs_src() do
      nil ->
        "none"

      path ->
        escaped = path |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
        ~s("#{escaped}")
    end
  end

  # -- pidfile -----------------------------------------------------------

  defp pidfile_path, do: Path.join(HighWire.home_dir(), "sidecar.json")

  # `by` names the HighWire VM that spawned the engine, so a pidfile
  # found later says whether the engine is this process's leftover or
  # another HighWire's live engine (see ours?/1).
  defp write_pidfile(port, os_pid) do
    body = %{"port" => port, "os_pid" => os_pid, "by" => System.pid()}

    case File.write(pidfile_path(), Jason.encode!(body)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "sidecar: could not write pidfile #{inspect(pidfile_path())}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp read_pidfile do
    with true <- File.exists?(pidfile_path()),
         {:ok, body} <- File.read(pidfile_path()),
         {:ok, map} <- Jason.decode(body),
         true <- is_map_key(map, "port") and is_map_key(map, "os_pid") do
      map
    else
      _ -> nil
    end
  end

  defp remove_pidfile(os_pid) do
    case read_pidfile() do
      %{"os_pid" => ^os_pid} -> File.rm(pidfile_path())
      _ -> :ok
    end
  rescue
    _ -> :ok
  end
end
