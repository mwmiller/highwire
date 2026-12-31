defmodule HighWire.BlobAccess do
  @moduledoc """
  The last time each blob was served or asked for, kept in DETS.

  A blob's mtime says when its bytes arrived, not when anyone asked to
  see them, and file atime is no stand-in: the blob index reads headers
  to learn kinds, and backups stamp whole trees. So the views record the
  ask here instead:

    * `HighWireWeb.BlobController` records the blob it serves at
      `/blob/<hex>`
    * `HighWire.Timeline` records the refs a page asks for with
      `want_blobs`

  Rows are `{hex, unix_seconds}`, keyed by the 64-character lowercase
  hex of the digest — the same key the store and the blob index use.
  Writes are casts into one process and the table syncs on a short
  timer, so a page never waits on disk. The table lives in
  `blob-access.dets` under the app home.

  A file that DETS cannot read is never deleted. On start, the app moves
  it to `blob-access.dets.corrupt-<time>`, opens an empty table at the
  usual path, and writes a warning that names both files.
  """

  use GenServer
  require Logger

  alias HighWire.Blob

  @table :highwire_blob_access
  @sync_ms 5_000
  # The longest prune window is one year. Keep a day of margin and drop
  # rows older than that on startup and once a day, so the table stays
  # bounded.
  @retention_s 366 * 86_400
  @cleanup_ms 86_400_000
  @closed %{open?: false, sync_timer: nil}

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Record that the blob behind `hex` was served or asked for now.
  """
  @spec touch(binary()) :: :ok
  def touch(hex) when is_binary(hex), do: touch_many([hex])
  def touch(_hex), do: :ok

  @doc """
  Record that the blobs behind these SSB refs were asked for now.

  Refs that are not valid sha256 blob ids are ignored, as are refs the
  store could never name.
  """
  @spec touch_refs([binary()]) :: :ok
  def touch_refs(refs) when is_list(refs) do
    refs
    |> Enum.flat_map(fn
      ref when is_binary(ref) ->
        case Blob.ref_to_hex(ref) do
          {:ok, hex} -> [hex]
          :error -> []
        end

      _other ->
        []
    end)
    |> touch_many()
  end

  def touch_refs(_refs), do: :ok

  @doc """
  Record one or more lowercase 64-hex keys as asked for now.
  """
  @spec touch_many([binary()]) :: :ok
  def touch_many(hexes) when is_list(hexes) do
    hexes = Enum.filter(hexes, &valid_hex?/1)

    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:touch, hexes})
    end

    :ok
  end

  def touch_many(_hexes), do: :ok

  @doc """
  Every recorded hex key with its last-served unix second, or
  `{:error, :unavailable}` when the view history cannot be read.
  """
  @spec all() :: {:ok, %{binary() => integer()}} | {:error, :unavailable}
  def all do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, :unavailable}

      pid ->
        try do
          GenServer.call(pid, :all, 15_000)
        catch
          :exit, _reason -> {:error, :unavailable}
        end
    end
  end

  # -- server ------------------------------------------------------------

  @impl true
  def init(_opts) do
    path = dets_path()
    File.mkdir_p!(Path.dirname(path))

    state = open_table(path, @table)

    if state.open? do
      cleanup()
      Process.send_after(self(), :cleanup, @cleanup_ms)
    end

    {:ok, state}
  end

  @doc false
  def open_table(path, table) do
    case open_and_check(path, table) do
      {:ok, state} -> state
      {:error, reason} -> recover(path, table, reason)
    end
  end

  defp open_and_check(path, table) do
    opts = [
      {:file, String.to_charlist(path)},
      {:type, :set},
      {:keypos, 1},
      {:repair, true},
      {:access, :read_write}
    ]

    case safe_open(table, opts) do
      {:ok, _} ->
        # DETS can open a damaged file and still fail on a read, so a full
        # read here decides whether the table is usable.
        case fold_all(table) do
          {:ok, _rows} ->
            {:ok, %{open?: true, sync_timer: nil}}

          {:error, reason} ->
            _ = :dets.close(table)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A damaged file can make DETS answer with an error tuple, another term,
  # or an exit. All of them mean the table did not open.
  defp safe_open(table, opts) do
    case :dets.open_file(table, opts) do
      {:ok, _} = ok -> ok
      {:error, _} = error -> error
      other -> {:error, other}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp recover(path, table, reason) do
    if corrupt_file?(reason) and File.regular?(path) do
      move_aside(path, table, reason)
    else
      Logger.warning("blob access: cannot open #{inspect(path)}: #{inspect(reason)}")
      @closed
    end
  end

  defp move_aside(path, table, reason) do
    backup = backup_path(path)

    case File.rename(path, backup) do
      :ok ->
        Logger.warning(
          "blob access: #{inspect(path)} is corrupt (#{inspect(reason)}). " <>
            "Moved it to #{inspect(backup)} and started with an empty table."
        )

        case open_and_check(path, table) do
          {:ok, state} ->
            state

          {:error, again} ->
            Logger.warning(
              "blob access: cannot open a new #{inspect(path)}: #{inspect(again)}; the access table is off."
            )

            @closed
        end

      {:error, move_reason} ->
        Logger.warning(
          "blob access: cannot open #{inspect(path)}: #{inspect(reason)}; cannot move it aside: #{inspect(move_reason)}"
        )

        @closed
    end
  end

  # A DETS error that is not an operating-system file error means the file
  # itself is not a table DETS can read.
  defp corrupt_file?({:file_error, _path, _posix}), do: false
  defp corrupt_file?(_reason), do: true

  defp backup_path(path) do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    unique_path("#{path}.corrupt-#{stamp}", 1)
  end

  defp unique_path(base, n) do
    candidate = if n == 1, do: base, else: "#{base}-#{n}"
    if File.exists?(candidate), do: unique_path(base, n + 1), else: candidate
  end

  @impl true
  def handle_cast({:touch, hexes}, %{open?: true} = state) do
    now = System.system_time(:second)
    :dets.insert(@table, Enum.map(hexes, &{&1, now}))

    state =
      if state.sync_timer,
        do: state,
        else: %{state | sync_timer: Process.send_after(self(), :sync, @sync_ms)}

    {:noreply, state}
  end

  def handle_cast({:touch, _hexes}, state), do: {:noreply, state}

  @impl true
  def handle_info(:sync, %{open?: true} = state) do
    :dets.sync(@table)
    {:noreply, %{state | sync_timer: nil}}
  end

  def handle_info(:sync, state), do: {:noreply, %{state | sync_timer: nil}}

  def handle_info(:cleanup, %{open?: true} = state) do
    cleanup()
    Process.send_after(self(), :cleanup, @cleanup_ms)
    {:noreply, state}
  end

  def handle_info(:cleanup, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:all, _from, %{open?: true} = state) do
    case fold_all(@table) do
      {:ok, rows} ->
        {:reply, {:ok, rows}, state}

      {:error, reason} ->
        Logger.warning("blob access: cannot read #{inspect(dets_path())}: #{inspect(reason)}")

        {:reply, {:error, :unavailable}, state}
    end
  end

  def handle_call(:all, _from, state), do: {:reply, {:error, :unavailable}, state}

  @impl true
  def terminate(_reason, %{open?: true}) do
    _ = :dets.close(@table)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # DETS answers a failed read with an error tuple instead of raising,
  # so a corrupt table must not be handed back as rows.
  defp fold_all(table) do
    case :dets.foldl(fn {hex, ts}, acc -> Map.put(acc, hex, ts) end, %{}, table) do
      rows when is_map(rows) -> {:ok, rows}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp cleanup do
    cutoff = System.system_time(:second) - @retention_s
    _ = :dets.select_delete(@table, [{{:"$1", :"$2"}, [{:<, :"$2", cutoff}], [true]}])
    :ok
  end

  defp dets_path, do: Path.join(HighWire.home_dir(), "blob-access.dets")

  defp valid_hex?(hex), do: is_binary(hex) and String.match?(hex, ~r/\A[0-9a-f]{64}\z/)
end
