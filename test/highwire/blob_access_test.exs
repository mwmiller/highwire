defmodule HighWire.BlobAccessTest do
  use ExUnit.Case, async: false

  alias HighWire.BlobAccess

  test "cleanup drops rows older than the retention window and keeps recent ones" do
    old = :crypto.hash(:sha256, "old-view") |> Base.encode16(case: :lower)
    fresh = :crypto.hash(:sha256, "fresh-view") |> Base.encode16(case: :lower)
    now = System.system_time(:second)

    :ok = :dets.insert(:highwire_blob_access, [{old, now - 400 * 86_400}, {fresh, now}])
    send(Process.whereis(BlobAccess), :cleanup)

    {:ok, rows} = BlobAccess.all()
    refute Map.has_key?(rows, old)
    assert rows[fresh] == now

    :dets.delete(:highwire_blob_access, fresh)
  end
end
