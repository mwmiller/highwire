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

    case :dets.open_file(@table, [
           {:file, String.to_charlist(path)},
           {:type, :set},
           {:keypos, 1},
           {:repair, true},
           {:access, :read_write}
         ]) do
      {:ok, @table} ->
        cleanup()
        Process.send_after(self(), :cleanup, @cleanup_ms)
        {:ok, %{open?: true, sync_timer: nil}}

      {:error, reason} ->
        Logger.warning("blob access: cannot open #{inspect(path)}: #{inspect(reason)}")
        {:ok, %{open?: false, sync_timer: nil}}
    end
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
    rows = :dets.foldl(fn {hex, ts}, acc -> Map.put(acc, hex, ts) end, %{}, @table)
    {:reply, {:ok, rows}, state}
  end

  def handle_call(:all, _from, state), do: {:reply, {:error, :unavailable}, state}

  @impl true
  def terminate(_reason, %{open?: true}) do
    _ = :dets.close(@table)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp cleanup do
    cutoff = System.system_time(:second) - @retention_s
    _ = :dets.select_delete(@table, [{{:"$1", :"$2"}, [{:<, :"$2", cutoff}], [true]}])
    :ok
  end

  defp dets_path, do: Path.join(HighWire.home_dir(), "blob-access.dets")

  defp valid_hex?(hex), do: is_binary(hex) and String.match?(hex, ~r/\A[0-9a-f]{64}\z/)
end
