defmodule HighWire.Ble.MacOS do
  @moduledoc """
  The macOS BLE backend, behind `HighWire.Ble.Adapter`.

  CoreBluetooth lives in a small Swift helper (`native/macos/ble/HighWireBle.swift`,
  built to `priv/ble/highwire-ble-macos`). The helper runs as a port and
  speaks one JSON object per line each way; this module turns its events
  into the messages `HighWire.Ble` expects.

  The helper path comes from `helper:` (in `adapter_opts:`), then the
  `HIGHWIRE_BLE_HELPER` environment variable, then the copy under the
  app's `priv/ble/` directory. `helper_args:` passes extra arguments to
  the helper (`--loopback` is the test transport).

  The GATT service layout is in `guides/ble-gatt.md`.
  """

  @behaviour HighWire.Ble.Adapter

  use GenServer

  require Logger

  @helper_name "highwire-ble-macos"

  @reasons %{
    "timeout" => :timeout,
    "not_found" => :not_found,
    "connect_failed" => :connect_failed,
    "disconnected" => :disconnected,
    "link_start_failed" => :link_start_failed
  }

  @impl HighWire.Ble.Adapter
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl HighWire.Ble.Adapter
  def scan(pid), do: GenServer.call(pid, :scan)

  @impl HighWire.Ble.Adapter
  def advertise(pid, advert), do: GenServer.call(pid, {:advertise, advert})

  @impl HighWire.Ble.Adapter
  def connect(pid, key, timeout, attempt),
    do: GenServer.call(pid, {:connect, key, timeout, attempt})

  @impl HighWire.Ble.Adapter
  def disconnect(pid, link), do: GenServer.call(pid, {:disconnect, link})

  @impl HighWire.Ble.Adapter
  def send_data(pid, link, data), do: GenServer.call(pid, {:send_data, link, data})

  @doc "The helper executable this adapter uses, or nil when none is found."
  @spec helper_path(keyword()) :: String.t() | nil
  def helper_path(opts \\ []) do
    configured = Keyword.get(opts, :helper) || System.get_env("HIGHWIRE_BLE_HELPER")

    cond do
      is_binary(configured) -> configured
      path = priv_helper() -> path
      true -> nil
    end
  end

  defp priv_helper do
    case :code.priv_dir(:highwire) do
      {:error, _reason} ->
        nil

      dir ->
        path = Path.join([to_string(dir), "ble", @helper_name])
        if File.regular?(path), do: path
    end
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    public_key = Keyword.fetch!(opts, :public_key)

    helper_args = Keyword.get(opts, :helper_args, [])

    with path when is_binary(path) <- helper_path(opts),
         true <- File.regular?(path) || {:error, {:helper_not_found, path}},
         {:ok, port} <- open_port(path, helper_args) do
      {:ok,
       %{
         port: port,
         owner: owner,
         public_key: public_key,
         attempts: %{},
         next_attempt: 1,
         buffer: ""
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp open_port(path, args) do
    port =
      Port.open({:spawn_executable, path}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :line,
        args: Enum.map(args, &to_charlist/1)
      ])

    {:ok, port}
  rescue
    error -> {:error, {:helper_failed, Exception.message(error)}}
  end

  @impl true
  def handle_call(:scan, _from, state) do
    {:reply, command(state, %{"cmd" => "scan"}), state}
  end

  def handle_call({:advertise, %{key: key}}, _from, state) when is_binary(key) do
    {:reply, command(state, %{"cmd" => "advertise", "key" => Base.encode64(key)}), state}
  end

  def handle_call({:connect, key, timeout, attempt}, _from, state)
      when is_binary(key) and is_integer(timeout) do
    id = Integer.to_string(state.next_attempt)

    state = %{
      state
      | attempts: Map.put(state.attempts, id, attempt),
        next_attempt: state.next_attempt + 1
    }

    message = %{
      "cmd" => "connect",
      "key" => Base.encode64(key),
      "attempt" => id,
      "timeoutMs" => timeout
    }

    case command(state, message) do
      :ok -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:disconnect, link}, _from, state) when is_binary(link) do
    {:reply, command(state, %{"cmd" => "disconnect", "link" => link}), state}
  end

  def handle_call({:send_data, link, data}, _from, state)
      when is_binary(link) and is_binary(data) do
    message = %{"cmd" => "send", "link" => link, "data" => Base.encode64(data)}
    {:reply, command(state, message), state}
  end

  @impl true
  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    full = state.buffer <> line
    {:noreply, handle_line(full, %{state | buffer: ""})}
  end

  def handle_info({port, {:data, {:noeol, partial}}}, %{port: port} = state) do
    {:noreply, %{state | buffer: state.buffer <> partial}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    {:stop, {:ble_helper_exited, status}, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if Port.info(state.port), do: Port.close(state.port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp command(state, map) do
    Port.command(state.port, [Jason.encode!(map), "\n"])
    :ok
  rescue
    ArgumentError -> {:error, :closed}
  end

  defp handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{"event" => event} = message} -> handle_event(event, message, state)
      {:ok, _other} -> state
      {:error, _reason} -> log_helper_line(line, state)
    end
  end

  defp log_helper_line(line, state) do
    case String.trim(line) do
      "" -> :ok
      text -> Logger.debug("ble helper: " <> text)
    end

    state
  end

  defp handle_event("discovered", %{"key" => encoded}, state) do
    case Base.decode64(encoded) do
      {:ok, key} ->
        send(state.owner, {:ble_discovered, self(), %{key: key}})
        state

      :error ->
        state
    end
  end

  defp handle_event(
         "up",
         %{"link" => link, "key" => encoded, "role" => "central", "attempt" => id},
         state
       ) do
    with {:ok, key} <- Base.decode64(encoded),
         {:ok, attempt, state} <- pop_attempt(state, id) do
      send(
        state.owner,
        {:ble_up, self(), link, %{key: key, role: :central, attempt: attempt}}
      )

      state
    else
      _other -> state
    end
  end

  defp handle_event("up", %{"link" => link, "key" => encoded, "role" => "peripheral"}, state) do
    case Base.decode64(encoded) do
      {:ok, key} ->
        send(state.owner, {:ble_up, self(), link, %{key: key, role: :peripheral}})
        state

      :error ->
        state
    end
  end

  defp handle_event("failed", %{"key" => encoded, "attempt" => id} = message, state) do
    with {:ok, key} <- Base.decode64(encoded),
         {:ok, attempt, state} <- pop_attempt(state, id) do
      reason = Map.get(@reasons, message["reason"], :connect_failed)
      send(state.owner, {:ble_failed, self(), key, reason, attempt})
      state
    else
      _other -> state
    end
  end

  defp handle_event("data", %{"link" => link, "data" => encoded}, state) do
    case Base.decode64(encoded) do
      {:ok, data} ->
        send(state.owner, {:ble_data, self(), link, data})
        state

      :error ->
        state
    end
  end

  defp handle_event("down", %{"link" => link} = message, state) do
    reason = Map.get(@reasons, message["reason"], :closed)
    send(state.owner, {:ble_down, self(), link, reason})
    state
  end

  defp handle_event(_event, _message, state), do: state

  defp pop_attempt(state, id) when is_binary(id) do
    case Map.pop(state.attempts, id) do
      {nil, _attempts} -> :error
      {attempt, attempts} -> {:ok, attempt, %{state | attempts: attempts}}
    end
  end

  defp pop_attempt(_state, _id), do: :error
end
