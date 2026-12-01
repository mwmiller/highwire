defmodule HighWire.ContactCacheTest do
  use ExUnit.Case, async: true

  alias HighWire.ContactCache

  setup do
    dir =
      Path.join(System.tmp_dir!(), "highwire-contacts-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, path: Path.join(dir, "contacts.dets"), dets: :highwire_contacts_test}
  end

  test "nothing stored reads as nothing", %{path: path, dets: dets} do
    pid = start_cache(:contacts_empty, path, dets)
    assert ContactCache.load(:contacts_empty) == ContactCache.empty()
    GenServer.stop(pid)
  end

  test "keys, edges and folded directions read back after a restart", %{path: path, dets: dets} do
    pid = start_cache(:contacts_write, path, dets)

    :ok = ContactCache.put_keys(["%one.sha256"], :contacts_write)
    :ok = ContactCache.put_edges([{"@alice.ed25519", "@bob.ed25519"}], :contacts_write)

    spate = %{
      key: "%one.sha256",
      anchor_ts: 10,
      author: "@alice.ed25519",
      contacts: ["@bob.ed25519"]
    }

    :ok = ContactCache.put_groups([{{"@alice.ed25519", :followed}, [spate]}], :contacts_write)
    GenServer.stop(pid)

    again = start_cache(:contacts_reread, path, dets)
    converged = ContactCache.load(:contacts_reread)

    assert converged.keys == MapSet.new(["%one.sha256"])
    assert converged.edges == MapSet.new([{"@alice.ed25519", "@bob.ed25519"}])
    assert converged.groups == %{{"@alice.ed25519", :followed} => [spate]}

    GenServer.stop(again)
  end

  test "a cache that is not running answers empty" do
    assert ContactCache.load(:no_such_cache) == ContactCache.empty()
  end

  defp start_cache(name, path, dets) do
    {:ok, pid} = ContactCache.start_link(name: name, path: path, dets: dets)
    pid
  end
end
