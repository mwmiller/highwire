defmodule HighWire.SSB.RelationsPersistenceTest do
  @moduledoc """
  The follow graph a session folded is still there when the next one
  starts, without the contact drain walking the store to refill it.

  Synchronous: the case restarts the supervised read model, which every
  page reads.
  """

  use ExUnit.Case, async: false

  alias HighWire.SSB.Relations

  test "edges are on the graph again when the session starts" do
    author = feed()
    followed = feed()

    Relations.fold(contact(author, followed, %{"following" => true}, 10))
    Relations.fold(contact(author, followed, %{"following" => true, "blocking" => true}, 20))

    # Let the write-through casts land before the process goes.
    :sys.get_state(Relations)

    :ok = Supervisor.terminate_child(HighWire.Supervisor, Relations)
    {:ok, _pid} = Supervisor.restart_child(HighWire.Supervisor, Relations)

    assert %{follows: [], blocked: [^followed]} = Relations.of(author)
    # The other index came back too: who names this feed. A blocked pair
    # reads as a block whichever index answers it.
    assert %{follows: [], blocked: [^author]} = Relations.incoming(followed)
  end

  defp feed,
    do: "@" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> "=.ed25519"

  defp contact(author, contact, fields, ts) do
    %{
      "key" => "%relations-persist-#{ts}-#{System.unique_integer([:positive])}.sha256",
      "value" => %{
        "author" => author,
        "timestamp" => ts,
        "content" => Map.merge(%{"type" => "contact", "contact" => contact}, fields)
      }
    }
  end
end
