defmodule HighWire.SSB.FeedAudit do
  @moduledoc """
  Whether this feed's own log tells one story.

  A feed is a sequence — 1, 2, 3, no number twice — and a second writer
  breaks it: two clients put different messages at one number, and each
  peer keeps whichever half it saw first. That is a fork, and nothing
  local repairs it. But the break is visible here, in this identity's
  own feed: the newest messages either count up cleanly or they do not.

  The window is the newest `@limit` messages, asked for with `reverse`
  so it follows the feed instead of its beginning. A fork further back
  than that is history the network settled long ago; the useful
  question is whether the feed is written once now.

  The answer is cached for a few minutes: the diagnostics page re-probes
  on a short timer, and reading the same page of messages every few
  seconds would put real load on the shared engine client for an answer
  that changes only when a message lands.
  """

  alias HighWire.SSB.Client

  @limit 500
  @fresh_ms 5 * 60 * 1000
  @timeout 8_000

  @typedoc """
  `{:ok, %{checked: n, last: seq}}` — a straight run to `last`;
  `{:fork, %{kind: :gap | :duplicate, at: seq, checked: n}}` — the first
  break in the window;
  `{:error, reason}` — the feed could not be read.
  """
  @type verdict :: {:ok, map()} | {:fork, map()} | {:error, term()}

  @doc """
  Audit the newest messages of `self_id`'s own feed, from the cache when
  a recent answer is already known.
  """
  @spec check(pid() | nil, String.t() | nil) :: verdict()
  def check(client, self_id) do
    case cached(self_id) do
      {:ok, verdict} ->
        verdict

      :miss ->
        verdict = audit(client, self_id)
        cache(self_id, verdict)
        verdict
    end
  end

  defp audit(nil, _self_id), do: {:error, :no_client}
  defp audit(_client, nil), do: {:error, :no_identity}

  defp audit(client, self_id) when is_binary(self_id) do
    case collect(client, self_id) do
      {:ok, seqs} -> judge(seqs)
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect(client, self_id) do
    args = [%{"id" => self_id, "limit" => @limit, "keys" => false, "reverse" => true}]

    case Client.stream(client, ["createHistoryStream"], args) do
      {:ok, ref} -> drain(ref, [])
      {:error, reason} -> {:error, reason}
    end
  catch
    _, reason -> {:error, reason}
  end

  # The engine may park a `{sync: true}` sentinel in front of a live
  # stream; it carries no message. A stream that goes quiet is read as
  # whatever arrived, which is what the timeout is for.
  #
  # With `reverse: true`, frames arrive newest first, and prepending
  # each one leaves the list oldest first for `judge/1`.
  defp drain(ref, seqs) do
    receive do
      {Client, ^ref, {:item, %{"sync" => true}}} -> {:ok, seqs}
      {Client, ^ref, {:item, item}} -> drain(ref, [sequence(item) | seqs])
      {Client, ^ref, :done} -> {:ok, seqs}
      {Client, ^ref, {:error, reason}} -> {:error, reason}
    after
      @timeout -> {:ok, seqs}
    end
  end

  # `keys: false` sends the value itself; a `keys: true` frame puts it
  # under "value". Both are read so the answer does not depend on how the
  # engine chose to answer.
  defp sequence(%{"value" => %{"sequence" => n}}) when is_integer(n), do: n
  defp sequence(%{"sequence" => n}) when is_integer(n), do: n
  defp sequence(_item), do: nil

  defp judge([]), do: {:error, :no_messages}

  defp judge(seqs) do
    seqs = Enum.reject(seqs, &is_nil/1)

    {fault, last} =
      Enum.reduce(seqs, {nil, nil}, fn
        seq, {nil, nil} -> {nil, seq}
        seq, {fault, prev} -> {fault || fault_at(prev, seq), seq}
      end)

    case {fault, last} do
      {nil, nil} -> {:error, :no_messages}
      {nil, last} -> {:ok, %{checked: length(seqs), last: last}}
      {fault, _last} -> {:fork, Map.put(fault, :checked, length(seqs))}
    end
  end

  defp fault_at(prev, seq) when seq == prev + 1, do: nil
  defp fault_at(prev, seq) when seq > prev + 1, do: %{kind: :gap, at: prev + 1}
  defp fault_at(_prev, seq), do: %{kind: :duplicate, at: seq}

  # -- cache ---------------------------------------------------------------

  defp cached(self_id) when is_binary(self_id) do
    case :persistent_term.get({__MODULE__, self_id}, nil) do
      {at, verdict} ->
        if System.monotonic_time(:millisecond) - at < @fresh_ms, do: {:ok, verdict}, else: :miss

      _ ->
        :miss
    end
  rescue
    _ -> :miss
  end

  defp cached(_self_id), do: :miss

  defp cache(self_id, verdict) when is_binary(self_id) do
    :persistent_term.put({__MODULE__, self_id}, {System.monotonic_time(:millisecond), verdict})
    :ok
  rescue
    _ -> :ok
  end

  defp cache(_self_id, _verdict), do: :ok
end
