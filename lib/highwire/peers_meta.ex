defmodule HighWire.PeersMeta do
  @moduledoc """
  Auxiliary peer metadata cache stored locally under HighWire.home_dir().

  This is strictly for UI hints (recency, usefulness signals). It must
  never override authoritative data from the engine/store. Treat it as
  a best-effort cache that can be pruned over time.
  """

  @path "peers_meta.json"

  # The stamps that record a working exchange with a peer.
  @reached_keys ~w(last_connected_at last_activity_at dial_ok_at)

  def path do
    Path.join([HighWire.home_dir(), @path])
  end

  def load do
    case File.read(path()) do
      {:ok, bin} ->
        case Jason.decode(bin) do
          {:ok, %{} = map} -> normalize(map)
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  def save(%{} = meta) do
    tmp = path() <> ".tmp"
    dir = Path.dirname(path())

    with :ok <- File.mkdir_p(dir),
         {:ok, bin} <- Jason.encode(meta, pretty: false),
         :ok <- File.write(tmp, bin),
         :ok <- File.rename(tmp, path()) do
      :ok
    else
      _ -> :error
    end
  end

  def get(meta, id) when is_binary(id) do
    case Map.get(meta, id) do
      nil -> %{}
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  def update(meta, id, fun) when is_binary(id) and is_function(fun, 1) do
    existing = get(meta, id)

    case fun.(existing) do
      %{} = next when next != existing -> Map.put(meta, id, next)
      _ -> meta
    end
  end

  @doc """
  When the cache last had a working exchange with this peer: the
  connection or activity time of a session, or the last dial that got a
  handshake. `0` when the cache only knows the address was announced.
  """
  @spec reached_at(map() | term()) :: non_neg_integer()
  def reached_at(meta) when is_map(meta) do
    Enum.reduce(@reached_keys, 0, fn key, at -> max(at, positive(meta[key])) end)
  end

  def reached_at(_meta), do: 0

  @doc "True when the cache saw a session at this key, not only an announcement."
  @spec reached?(map() | term()) :: boolean()
  def reached?(meta), do: reached_at(meta) > 0

  @doc """
  A network report assembled from the cache alone — the shape
  `HighWire.Timeline.network/0` hands the view, with every engine-side
  fact absent rather than guessed: no connections (a live session is
  something only the engine can attest to), no dial ledger, no cap.

  Keyed peers become address-book rows, newest reached first, and only
  the ones we reached: an address the cache only saw announced has no
  place on the page, the same rule the live report applies. Feed-id
  entries describe connection recency, which says nothing about an
  address, so they are left out.

  The same reached entries ride along as `peer_meta`, the map the live
  report carries. The constellation reads its reached ring from there,
  so the seeded peers draw with the time the cache holds — bright and
  near for the newest, dim and far for the oldest — instead of all at
  once as cold entries.

  This is what the constellation opens with when the engine is down, so
  a cache from a working session still shows the peers we last knew
  instead of an empty sky. The engine's report supersedes it on the next
  poll that answers.
  """
  @spec seed_report(map() | term()) :: map()
  def seed_report(%{} = meta) do
    reached = reached_entries(meta)

    %{
      "connections" => [],
      "knownPeers" => Enum.map(reached, fn {address, value} -> seeded_peer(address, value) end),
      "dialTry" => [],
      "peer_meta" => Map.new(reached),
      "seeded" => true
    }
  end

  def seed_report(_meta), do: seed_report(%{})

  # A cache entry may key on either an address or a feed id; only an
  # address names a peer the constellation can place, and only one we
  # reached earns a place. Newest reached first.
  defp reached_entries(meta) do
    meta
    |> Enum.filter(fn {key, value} ->
      is_binary(key) and is_map(value) and String.starts_with?(key, "net:") and reached?(value)
    end)
    |> Enum.sort_by(fn {_key, value} -> -reached_at(value) end)
  end

  defp seeded_peer(address, value) do
    peer = %{"address" => address}
    if source = value["source"], do: Map.put(peer, "source", source), else: peer
  end

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_n), do: 0

  defp normalize(meta) do
    Enum.reduce(meta, %{}, fn
      {k, v}, acc when is_binary(k) and is_map(v) -> Map.put(acc, k, v)
      _, acc -> acc
    end)
  end
end
