defmodule HighWire.SSB.FeedAuditTest do
  @moduledoc """
  The own-feed sequence check: a straight run is one writer, a repeat or
  a hole is a fork.
  """

  use ExUnit.Case, async: true

  alias HighWire.SSB.FeedAudit

  @id "@me=.ed25519"

  test "a feed that counts up cleanly is one writer" do
    assert {:ok, %{checked: 3, last: 3}} = FeedAudit.check(fake(1..3), @id <> "clean")
  end

  test "a repeated sequence is a fork" do
    assert {:fork, %{kind: :duplicate, at: 2, checked: 4}} =
             FeedAudit.check(fake([1, 2, 2, 3]), @id <> "duplicate")
  end

  test "a hole is a fork, named at the number that is missing" do
    assert {:fork, %{kind: :gap, at: 3}} = FeedAudit.check(fake([1, 2, 4]), @id <> "gap")
  end

  test "an empty feed is not a verdict" do
    assert {:error, :no_messages} = FeedAudit.check(fake([]), @id <> "empty")
  end

  test "a missing client or identity says so rather than guessing" do
    assert {:error, :no_client} = FeedAudit.check(nil, @id <> "noclient")
    assert {:error, :no_identity} = FeedAudit.check(self(), nil)
  end

  # The engine's frames stand in: a `reverse: true` stream answers
  # newest first, one message per frame, then done.
  defp fake(seqs) do
    items = seqs |> Enum.reverse() |> Enum.map(&%{"sequence" => &1})
    start_supervised!({__MODULE__.FakeStream, items})
  end

  defmodule FakeStream do
    use GenServer

    def start_link(items), do: GenServer.start_link(__MODULE__, items)
    def child_spec(items), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [items]}}

    @impl true
    def init(items), do: {:ok, items}

    @impl true
    def handle_call({:stream, _name, _args, subscriber}, _from, items) do
      ref = make_ref()
      Enum.each(items, &send(subscriber, {HighWire.SSB.Client, ref, {:item, &1}}))
      send(subscriber, {HighWire.SSB.Client, ref, :done})
      {:reply, {:ok, ref}, items}
    end
  end
end
