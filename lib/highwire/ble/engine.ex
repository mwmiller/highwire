defmodule HighWire.Ble.Engine do
  @moduledoc """
  The erlbutt side of the BLE bridge.

  Inbound BLE links become a TCP connection to our own erlbutt listener.
  Outbound BLE links become a `ssb_peer:start/3` dial in a spawned
  engine, through the loopback listener the bridge opened first. All
  calls into erlbutt live here.

  Outbound is off when there is no spawned engine (`engine_node` is nil,
  as for an attached engine), and stays off when an erpc call fails with
  `:no_engine`.
  """

  alias HighWire.SSB.Sidecar

  @default_dial_timeout 60_000
  @check_timeout 5_000

  @doc "The engine node to use, from options or the sidecar."
  @spec engine_node(keyword()) :: atom() | nil
  def engine_node(opts \\ []), do: Keyword.get(opts, :node, Sidecar.engine_node())

  @doc "Open a TCP connection to the local erlbutt listener."
  @spec inbound_connect(non_neg_integer()) ::
          {:ok, :gen_tcp.socket()} | {:error, term()}
  def inbound_connect(port) when is_integer(port) do
    :gen_tcp.connect(
      {127, 0, 0, 1},
      port,
      [:binary, active: false, packet: :raw, nodelay: true],
      5_000
    )
  end

  @doc "Whether erlbutt already holds a live connection for this raw key."
  @spec connected?(binary(), atom() | nil) :: boolean()
  def connected?(raw_key, node) when is_binary(raw_key) and is_atom(node) and not is_nil(node) do
    case erpc_call(node, :peer_registry, :find, [raw_key], @check_timeout) do
      {:ok, _pid} -> true
      _other -> false
    end
  rescue
    _error -> false
  end

  def connected?(_raw_key, _node), do: false

  @doc """
  Dial the remote peer for `raw_key` through the loopback port.

  Run this in a task, not in a GenServer: `ssb_peer:start/3` blocks in
  its `init` until the TCP connect and the Secret Handshake finish, and
  it can retry network ids with sleeps of up to 30 s.

  Calls `ssb_peer:request_ebt/1` only after `start/3` answers `{ok, pid}`.
  """
  @spec dial(non_neg_integer(), binary(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  def dial(port, raw_key, opts \\ []) when is_integer(port) and is_binary(raw_key) do
    node = engine_node(opts)
    timeout = Keyword.get(opts, :timeout, @default_dial_timeout)

    if is_nil(node) do
      {:error, :no_engine}
    else
      dial_node(node, port, raw_key, timeout)
    end
  end

  defp dial_node(node, port, raw_key, timeout) do
    if connected?(raw_key, node) do
      {:error, :already_connected}
    else
      start_peer(node, port, raw_key, timeout)
    end
  end

  defp start_peer(node, port, raw_key, timeout) do
    case erpc_call(node, :ssb_peer, :start, [{127, 0, 0, 1}, port, raw_key], timeout) do
      {:ok, pid} -> request_ebt(node, pid)
      :ignore -> {:error, :already_connected}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  end

  defp request_ebt(node, pid) do
    case erpc_call(node, :ssb_peer, :request_ebt, [pid], @check_timeout) do
      :ok -> {:ok, pid}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  end

  defp erpc_call(node, mod, fun, args, timeout) do
    :erpc.call(node, mod, fun, args, timeout)
  catch
    :error, {:erpc, _reason} -> {:error, :no_engine}
    :error, :timeout -> {:error, :no_engine}
    :error, _reason -> {:error, :engine_error}
  end
end
