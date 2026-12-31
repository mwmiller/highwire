defmodule HighWire.Ble.Policy do
  @moduledoc """
  Decides which nearby peers to dial and when to try again.

  HighWire's BLE dials do not go through erlbutt's peer dialer, so this
  module owns the two limits the dialer would otherwise give us:

    * at most `max_dials` dials in flight at once (below erlbutt's own
      cap of 10);
    * after a failed dial for a key, wait before trying that key again,
      doubling from `retry_base_ms` up to `retry_max_ms`. A successful
      dial clears the wait.
  """

  defstruct max_dials: 3,
            retry_base_ms: 30_000,
            retry_max_ms: 300_000,
            inflight: MapSet.new(),
            failures: %{}

  @type key :: binary()
  @type t :: %__MODULE__{}

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      max_dials: Keyword.get(opts, :max_dials, 3),
      retry_base_ms: Keyword.get(opts, :retry_base_ms, 30_000),
      retry_max_ms: Keyword.get(opts, :retry_max_ms, 300_000)
    }
  end

  @doc """
  Keys to dial now, in stable key order. A key is chosen when it is
  nearby, known, not connected, not already being dialed, not in
  backoff, and the dial cap has a free slot.
  """
  @spec choose(t(), [key()], MapSet.t(key()), MapSet.t(key()), integer()) :: [key()]
  def choose(%__MODULE__{} = policy, nearby, known, connected, now) do
    slots = max(policy.max_dials - MapSet.size(policy.inflight), 0)

    nearby
    |> Enum.uniq()
    |> Enum.filter(&candidate?(policy, &1, known, connected, now))
    |> Enum.sort()
    |> Enum.take(slots)
  end

  @spec dial_started(t(), key()) :: t()
  def dial_started(%__MODULE__{} = policy, key) do
    %{policy | inflight: MapSet.put(policy.inflight, key)}
  end

  @spec dial_ok(t(), key()) :: t()
  def dial_ok(%__MODULE__{} = policy, key) do
    %{
      policy
      | inflight: MapSet.delete(policy.inflight, key),
        failures: Map.delete(policy.failures, key)
    }
  end

  @spec dial_failed(t(), key(), integer()) :: t()
  def dial_failed(%__MODULE__{} = policy, key, now) do
    attempts = get_in(policy.failures, [key, :attempts]) || 0
    attempts = attempts + 1

    failure = %{
      attempts: attempts,
      next_at: now + delay(policy, attempts)
    }

    %{
      policy
      | inflight: MapSet.delete(policy.inflight, key),
        failures: Map.put(policy.failures, key, failure)
    }
  end

  @doc "When a failed key may be tried again, or nil when it is not in backoff."
  @spec next_retry_at(t(), key()) :: integer() | nil
  def next_retry_at(%__MODULE__{failures: failures}, key) do
    case Map.get(failures, key) do
      %{next_at: next_at} -> next_at
      nil -> nil
    end
  end

  @spec inflight?(t(), key()) :: boolean()
  def inflight?(%__MODULE__{inflight: inflight}, key), do: MapSet.member?(inflight, key)

  @spec delay(t(), pos_integer()) :: pos_integer()
  def delay(%__MODULE__{retry_base_ms: base, retry_max_ms: max}, attempts) do
    min(base * Integer.pow(2, attempts - 1), max)
  end

  defp candidate?(policy, key, known, connected, now) do
    MapSet.member?(known, key) and
      not MapSet.member?(connected, key) and
      not inflight?(policy, key) and
      not backing_off?(policy, key, now)
  end

  defp backing_off?(%__MODULE__{failures: failures}, key, now) do
    case Map.get(failures, key) do
      %{next_at: next_at} -> next_at > now
      nil -> false
    end
  end
end
