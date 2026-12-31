defmodule HighWire.Ble.Link do
  @moduledoc """
  One BLE link bridged to one TCP socket.

  Bytes from TCP go to the adapter; bytes from the adapter go to TCP.
  When either side closes, the other side closes too and the process
  stops normal. The owner (`HighWire.Ble`) monitors this process.

  The TCP socket starts in passive mode and is read one message at a
  time (`active: :once`), so a slow adapter send stops new TCP data
  instead of growing the mailbox.

  The process closes the socket and disconnects the BLE link once, in
  `terminate/2`.
  """

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def ble_data(pid, data), do: GenServer.cast(pid, {:ble_data, data})
  def ble_down(pid, reason), do: GenServer.cast(pid, {:ble_down, reason})

  @impl true
  def init(opts) do
    state = %{
      adapter: Keyword.fetch!(opts, :adapter),
      adapter_pid: Keyword.fetch!(opts, :adapter_pid),
      ble_link: Keyword.fetch!(opts, :ble_link),
      socket: Keyword.fetch!(opts, :socket)
    }

    {:ok, state}
  end

  @doc "Start reading from the socket. Call after the socket is transferred to this process."
  def activate(pid), do: GenServer.cast(pid, :activate)

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    case state.adapter.send_data(state.adapter_pid, state.ble_link, data) do
      :ok ->
        case :inet.setopts(socket, active: :once) do
          :ok -> {:noreply, state}
          {:error, _reason} -> {:stop, :normal, state}
        end

      {:error, _reason} ->
        {:stop, :normal, state}
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state),
    do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_cast(:activate, state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  def handle_cast({:ble_data, data}, state) do
    case :gen_tcp.send(state.socket, data) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  def handle_cast({:ble_down, _reason}, state), do: {:stop, :normal, state}

  @impl true
  def terminate(_reason, state) do
    _ = :gen_tcp.close(state.socket)
    _ = state.adapter.disconnect(state.adapter_pid, state.ble_link)
    :ok
  end
end
