defmodule HighWire.Ble.KnownKeys do
  @moduledoc """
  Turns the local account's contacts into the raw public keys that
  `HighWire.Ble` may dial.

  The source is the account's follow list, minus feeds it blocks and
  minus itself. A follow is an SSB feed id (`@...=.ed25519`); the BLE
  adapter works with the raw 32-byte public key, so each id is decoded
  here. Malformed ids are skipped.
  """

  alias HighWire.FeedId
  alias HighWire.SSB.Keys

  @doc """
  Raw public keys to dial from a contacts map with `:self_id`,
  `:follows` and `:blocked`.
  """
  @spec keys(map()) :: MapSet.t(binary())
  def keys(%{self_id: self_id, follows: follows, blocked: blocked}) do
    blocked = MapSet.new(blocked)

    follows
    |> Enum.uniq()
    |> Enum.reject(&(&1 == self_id or MapSet.member?(blocked, &1)))
    |> Enum.flat_map(&feed_key/1)
    |> MapSet.new()
  end

  defp feed_key(id) do
    if FeedId.valid?(id), do: [Keys.id_to_public(id)], else: []
  rescue
    _error -> []
  end
end
