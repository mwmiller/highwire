defmodule HighWire.SSB.ProfilePersistenceTest do
  @moduledoc """
  The names and pictures a session resolved are still there when the
  next one starts, before the engine has said anything.

  Synchronous: the case restarts the supervised read model, which every
  other page reads.
  """

  use ExUnit.Case, async: false

  alias HighWire.SSB.Profile

  test "about info is on the table again when the session starts" do
    id = "@profile-persist-#{System.unique_integer([:positive])}.ed25519"

    :ok = Profile.put_about(id, %{"name" => "Kept Name", "description" => "a bio"})
    :ok = Profile.put_about_id(id)
    Profile.put_all(%{id => %{image: "&kept=.sha256"}})
    :ok = Profile.put_rev(42)

    # Let the write-through casts land before the process goes.
    :sys.get_state(Profile)

    :ok = Supervisor.terminate_child(HighWire.Supervisor, Profile)
    {:ok, _pid} = Supervisor.restart_child(HighWire.Supervisor, Profile)

    assert Profile.get(id) == %{
             name: "Kept Name",
             image: "&kept=.sha256",
             description: "a bio"
           }

    assert Profile.rev() == 42
    assert MapSet.member?(Profile.about_ids(), id)
  end
end
