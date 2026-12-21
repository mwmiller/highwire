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

  test "frames without an integer sequence are skipped" do
    items = [
      %{"sequence" => 3},
      %{"value" => %{"content" => "no sequence"}},
      %{"sequence" => 2},
      %{"sequence" => "1"},
      %{"sequence" => nil},
      %{"sequence" => 1}
    ]

    client = start_supervised!({__MODULE__.FakeStream, items})

    assert {:ok, %{checked: 3, last: 3}} = FeedAudit.check(client, @id <> "junk")
  end

  test "the sync sentinel ends the read where it lands" do
    items = [%{"sequence" => 2}, %{"sync" => true}, %{"sequence" => 1}]
    client = start_supervised!({__MODULE__.FakeStream, items})

    # The frame after the sentinel is never read: the list stops at 2.
    assert {:ok, %{checked: 1, last: 2}} = FeedAudit.check(client, @id <> "sync")
  end

  test "an error frame is the error, not a verdict" do
    items = [%{"sequence" => 2}, {:error, :boom}, %{"sequence" => 1}]
    client = start_supervised!({__MODULE__.FakeStream, items})

    assert {:error, :boom} = FeedAudit.check(client, @id <> "error")
  end

  # The stream opens and then says nothing. The drain waits out its
  # timeout and reads what arrived — nothing — as no messages.
  test "a stream that opens and goes quiet times out to no verdict" do
    client = start_supervised!({__MODULE__.FakeStream, :silent})

    assert {:error, :no_messages} = FeedAudit.check(client, @id <> "silent")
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

      # `:silent` opens the stream and sends nothing at all, not even
      # :done — the shape the drain's timeout is for.
      unless items == :silent do
        # A map is an item frame; any other term is sent as it stands.
        Enum.each(items, fn
          item when is_map(item) -> send(subscriber, {HighWire.SSB.Client, ref, {:item, item}})
          frame -> send(subscriber, {HighWire.SSB.Client, ref, frame})
        end)

        send(subscriber, {HighWire.SSB.Client, ref, :done})
      end

      {:reply, {:ok, ref}, items}
    end
  end
end
