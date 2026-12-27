defmodule HighWire.TimelineCache do
  @moduledoc """
  The first screen of the last feed, kept in DETS, so a new session opens
  on the rows the last one closed instead of an empty page while the
  engine boots.

  The Timeline builds its full payload at every finalize; only the part
  the first render needs is kept here — the feed rows, the profiles they
  name, the like counts, the author index the rows resolve against, the
  viewer's own id, the follow list, the blocked ids and the contacts draw
  the rail reads. Suggestions are not kept here: HighWire.Suggester owns
  their disk cache, so there is only one copy. The flat message corpus
  search runs over is not kept: search answers from its own index, and
  those two thousand projections are most of the file.

  The cache is not a source of truth. The first payload the window
  builds replaces it wholesale, exactly as it replaces the empty page,
  and a file that is missing or unreadable reads as nothing.

  The cache is also only ever the public feed. The store keeps private
  messages sealed, and a decrypted one reaches a view as a paged row
  rather than through this payload — but this file is plaintext, so a
  private row is dropped here as well, whatever the caller hands over.

  One writer for this snapshot: the Timeline writes it through this
  process and reads it back when it starts. The DETS table is named for
  the process, so tests can run their own instance beside the
  application's.
  """

  use GenServer

  require Logger

  @doc "Start the cache. `:path` and `:name` override the file and names (tests)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The last snapshot saved, or nil when there is nothing usable to show."
  @spec load(atom()) :: map() | nil
  def load(server \\ __MODULE__) do
    if Process.whereis(server), do: GenServer.call(server, :load, 5_000), else: nil
  end

  @doc "Save the first screen of a payload for the next session."
  @spec save(map(), atom()) :: :ok
  def save(payload, server \\ __MODULE__) do
    if Process.whereis(server), do: GenServer.call(server, {:save, payload}, 5_000), else: :ok
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path, dets_path())
    table = Keyword.get(opts, :name, __MODULE__)

    state = %{table: table, open?: open?(path, table)}

    drop_legacy_file(path)
    {:ok, state}
  end

  @impl true
  def handle_call(:load, _from, state) do
    payload =
      case read(state) do
        %{feed: feed} = payload when is_list(feed) -> payload
        _ -> nil
      end

    {:reply, payload, state}
  end

  def handle_call({:save, %{feed: feed} = payload}, _from, state) when is_list(feed) do
    write(state, first_screen(payload))
    {:reply, :ok, state}
  end

  def handle_call({:save, _payload}, _from, state), do: {:reply, :ok, state}

  @impl true
  def terminate(_reason, state) do
    if state.open?, do: close(state.table)
    :ok
  end

  # What the first render reads: the rows, the profiles they name, the
  # likes and the index the sentences resolve against, the viewer's own
  # id, the image revision the avatars were drawn at, and the follows,
  # blocks, and contacts draw the rail reads.
  defp first_screen(payload) do
    %{
      feed: Enum.reject(payload.feed, &private?/1),
      profiles: Map.get(payload, :profiles, %{}),
      like_counts: Map.get(payload, :like_counts, %{}),
      index: Map.get(payload, :index, %{}),
      self_id: Map.get(payload, :self_id),
      blob_rev: Map.get(payload, :blob_rev, 0),
      follows: Map.get(payload, :follows, []),
      blocked: Map.get(payload, :blocked, []),
      contacts: Map.get(payload, :contacts, [])
    }
  end

  # A feed row holds its head message under `msg` and its newest replies
  # under `recent`; either marked private takes the row out of the cache.
  defp private?(%{msg: msg} = row) do
    private_message?(msg) or
      Enum.any?(List.wrap(Map.get(row, :recent)), &private_message?/1)
  end

  defp private?(msg), do: private_message?(msg)

  defp private_message?(%{"value" => value}) when is_map(value) do
    value["private"] == true or private_content?(value["content"])
  end

  defp private_message?(_), do: false

  # The shapes a decrypted message carries: the patched `private` flag on
  # the value, or the recipients it was sealed for inside its content.
  defp private_content?(%{"private" => true}), do: true
  defp private_content?(%{"recps" => recps}) when is_list(recps), do: recps != []
  defp private_content?(_), do: false

  defp open?(path, table) do
    File.mkdir_p!(Path.dirname(path))

    case :dets.open_file(table, [
           {:file, String.to_charlist(path)},
           {:type, :set},
           {:keypos, 1},
           {:repair, true},
           {:access, :read_write}
         ]) do
      {:ok, ^table} ->
        true

      {:error, reason} ->
        Logger.warning("timeline cache: cannot open #{inspect(path)}: #{inspect(reason)}")
        false
    end
  rescue
    error ->
      Logger.warning("timeline cache: cannot open #{inspect(path)}: #{Exception.message(error)}")
      false
  end

  defp read(%{open?: false}), do: nil

  defp read(%{table: table}) do
    case :dets.lookup(table, :snapshot) do
      [{:snapshot, payload}] when is_map(payload) -> payload
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp write(%{open?: false}, _payload), do: :ok

  defp write(%{table: table}, payload) do
    :dets.insert(table, {:snapshot, payload})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close(table) do
    _ = :dets.close(table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The previous build kept the whole payload in one plain file beside
  # this one. It is not read again, and it can hold rows this cache would
  # not keep, so the first start under this shape removes it.
  defp drop_legacy_file(path) do
    legacy = Path.join(Path.dirname(path), "timeline.cache")
    if legacy != path, do: File.rm(legacy)
    :ok
  end

  defp dets_path, do: Path.join(HighWire.home_dir(), "timeline.dets")
end
