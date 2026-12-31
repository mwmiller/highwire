defmodule HighWire.BlobAccessTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HighWire.BlobAccess

  setup do
    dir =
      Path.join(System.tmp_dir!(), "highwire-blob-access-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    # The test env logs at :error only, so open the level for these checks.
    level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: level) end)

    %{dir: dir}
  end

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

  test "a file that does not open is moved aside and a new empty table opens", %{dir: dir} do
    garbage = "not a dets table " <> :crypto.strong_rand_bytes(64)
    backup = assert_recovers(dir, garbage)
    assert File.read!(backup) == garbage
  end

  test "a table whose read fails is moved aside and a new empty table opens", %{dir: dir} do
    path = table_path(dir)
    table = table_name()

    {:ok, ^table} =
      :dets.open_file(table, file: String.to_charlist(path), type: :set, keypos: 1)

    rows = for i <- 1..200, do: {hex("row-#{i}"), i}
    :ok = :dets.insert(table, rows)
    :ok = :dets.close(table)

    # Blank a block in the middle of the table body. DETS still opens the
    # file with repair on, but a full read fails on the damaged object.
    bin = File.read!(path)
    cut = div(byte_size(bin), 2)

    bad =
      binary_part(bin, 0, cut) <>
        :binary.copy(<<0xFF>>, 100) <>
        binary_part(bin, cut + 100, byte_size(bin) - cut - 100)

    # Check the bad file gives this path: DETS opens it, the read fails.
    probe = Path.join(dir, "probe.dets")
    File.write!(probe, bad)
    probe_table = table_name()

    {:ok, ^probe_table} =
      :dets.open_file(probe_table,
        file: String.to_charlist(probe),
        type: :set,
        keypos: 1,
        repair: true
      )

    assert {:error, _} = :dets.foldl(fn row, acc -> [row | acc] end, [], probe_table)
    # The close of a damaged table also answers with an error; the name frees.
    _ = :dets.close(probe_table)
    File.rm!(probe)

    backup = assert_recovers(dir, bad, table)
    assert File.exists?(backup)
    assert File.stat!(backup).size > 0
  end

  # Writes `bad` at the usual access-table path, opens it, and checks that
  # the open recovers: a working empty table at the path, the bad file
  # kept under a backup name, and a warning that names the backup.
  defp assert_recovers(dir, bad, table \\ table_name()) do
    path = table_path(dir)
    File.write!(path, bad)

    log =
      capture_log(fn ->
        send(self(), {:state, BlobAccess.open_table(path, table)})
      end)

    assert_received {:state, state}
    assert state.open?

    key = hex("recovered")
    now = System.system_time(:second)
    :ok = :dets.insert(table, {key, now})
    assert [{^key, ^now}] = :dets.lookup(table, key)
    :ok = :dets.close(table)

    assert [backup] = Path.wildcard(path <> ".corrupt-*")
    assert log =~ "corrupt"
    assert log =~ backup
    backup
  end

  defp table_path(dir), do: Path.join(dir, "blob-access.dets")

  defp table_name do
    :"highwire_blob_access_test_#{System.unique_integer([:positive])}"
  end

  defp hex(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
