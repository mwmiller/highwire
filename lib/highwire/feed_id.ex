defmodule HighWire.FeedId do
  @moduledoc """
  A cheap spelling check for SSB feed ids.

  An SSB feed id is `@`, then standard base64 (the `+` and `/` alphabet,
  with optional trailing `=` padding), then `.ed25519`. This check stops
  ids that use the URL-safe alphabet (`-`, `_`) or other characters that
  cannot appear in standard base64, without decoding the body. It is not
  a full base64 check: it does not verify the decoded length or the
  padding bits.
  """

  @pattern ~r/\A@[A-Za-z0-9+\/]+={0,2}\.ed25519\z/

  @doc "Whether `id` has the spelling of a feed id."
  @spec valid?(term()) :: boolean()
  def valid?(id) when is_binary(id), do: Regex.match?(@pattern, id)
  def valid?(_), do: false
end
