defmodule HighWire.DraftsTest do
  @moduledoc """
  The store behind a composer that outlives the page: one file per
  identity, a draft per box, and nothing kept for an empty box.
  """

  # Not async: drafts are a global store under the app home, and the
  # cases turn the store on for their own length.
  use ExUnit.Case, async: false

  alias HighWire.Drafts

  @me "@drafts-test=.ed25519"
  @other "@drafts-other=.ed25519"

  setup do
    previous = Application.get_env(:highwire, :drafts)
    Application.put_env(:highwire, :drafts, enabled: true)

    # Each case starts from an empty store: a draft one case kept stays
    # cached in the running store after its files are wiped, and would
    # otherwise ride along in the file the next case inspects.
    File.rm_rf(dir())
    reboot()

    on_exit(fn ->
      if previous,
        do: Application.put_env(:highwire, :drafts, previous),
        else: Application.delete_env(:highwire, :drafts)

      File.rm_rf(dir())
    end)

    :ok
  end

  test "a draft comes back for the identity and box that wrote it" do
    assert Drafts.get(@me, Drafts.compose_key()) == nil

    assert :ok = Drafts.put(@me, Drafts.compose_key(), %{"body" => "half a thought"})
    assert Drafts.get(@me, Drafts.compose_key()) == %{"body" => "half a thought"}
    assert Drafts.get(@other, Drafts.compose_key()) == nil
    assert Drafts.get(@me, Drafts.reply_key("%thread=.sha256")) == nil
  end

  test "a draft is still there for the next run of the store" do
    key = Drafts.reply_key("%thread=.sha256")
    assert :ok = Drafts.put(@me, key, %{"body" => "an answer", "branch" => "%parent=.sha256"})

    reboot()

    assert Drafts.get(@me, key) == %{"body" => "an answer", "branch" => "%parent=.sha256"}
  end

  test "clearing a draft drops the entry, and the file with the last one" do
    assert :ok = Drafts.put(@me, Drafts.compose_key(), %{"body" => "words"})
    assert File.regular?(Drafts.path(@me))

    assert :ok = Drafts.clear(@me, Drafts.compose_key())
    assert Drafts.get(@me, Drafts.compose_key()) == nil
    refute File.exists?(Drafts.path(@me))
  end

  test "an empty box is not worth coming back to" do
    assert :ok = Drafts.put(@me, Drafts.compose_key(), %{"body" => "   \n"})
    assert Drafts.get(@me, Drafts.compose_key()) == nil
    refute File.exists?(Drafts.path(@me))
  end

  test "a feed id with a slash still lands in one plain file" do
    path = Drafts.path("@a/key=.ed25519")

    assert Path.dirname(path) == dir()
    refute String.contains?(Path.basename(path), "/")
    assert String.ends_with?(path, ".json")
  end

  defp dir, do: Path.dirname(Drafts.path(@me))

  defp reboot do
    _ = Supervisor.terminate_child(HighWire.Supervisor, Drafts)
    {:ok, _pid} = Supervisor.restart_child(HighWire.Supervisor, Drafts)
    :ok
  end
end
