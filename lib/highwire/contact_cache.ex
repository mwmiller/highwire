defmodule HighWire.ContactCache do
  @moduledoc """
  The store-wide contact drain's converged state on disk: the message
  keys it has already folded, the follow edges those messages named, and
  the collapsed rows a payload renders from.

  The drain reads every contact message in the store — hundreds of
  thousands on a long-lived node — and each batch folds inside the
  Timeline, where that work delays the payload every page waits on.
  Keeping what the last session converged lets a boot resume the drain
  from its cursor instead of walking and folding that history again.
  The keys are what make a message the cursor re-delivers free, so the
  cursor only has to be roughly right.

  Rows are written per key, per edge and per direction as a batch folds,
  so a batch costs what it changed rather than a rewrite of the graph.
  A missing or unreadable file reads as nothing, which is the safe
  answer for a cache: the next pass folds the store again. The DETS
  table is named for the process, so tests can run their own instance
  beside the application's.
  """

  use GenServer

  require Logger

  @table :highwire_contacts

  @type group :: {binary(), atom()}
  @type converged :: %{
          keys: MapSet.t(binary()),
          edges: MapSet.t({binary(), binary()}),
          groups: %{optional(group()) => [map()]}
        }

  @doc "Start the cache. `:path`, `:name` and `:dets` override the file and names (tests)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Everything the last session converged, or nothing when nothing is stored."
  @spec load(atom()) :: converged()
  def load(server \\ __MODULE__) do
    if Process.whereis(server), do: GenServer.call(server, :load, 30_000), else: empty()
  end

  @doc "What an empty cache reads as."
  @spec empty() :: converged()
  def empty, do: %{keys: MapSet.new(), edges: MapSet.new(), groups: %{}}

  @doc "Record the message keys a batch folded."
  @spec put_keys([binary()], atom()) :: :ok
  def put_keys(keys, server \\ __MODULE__), do: ask(server, {:keys, keys})

  @doc "Record the follow edges a batch added."
  @spec put_edges([{binary(), binary()}], atom()) :: :ok
  def put_edges(edges, server \\ __MODULE__), do: ask(server, {:edges, edges})

  @doc "Record the collapsed directions a batch re-folded."
  @spec put_groups([{group(), [map()]}], atom()) :: :ok
  def put_groups(groups, server \\ __MODULE__), do: ask(server, {:groups, groups})

  defp ask(server, message) do
    if Process.whereis(server), do: GenServer.call(server, message, 5_000), else: :ok
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path, dets_path())
    dets = Keyword.get(opts, :dets, @table)

    state = %{dets: dets, open?: open?(path, dets)}

    {:ok, state}
  end

  @impl true
  def handle_call(:load, _from, state), do: {:reply, read(state), state}

  def handle_call({:keys, keys}, _from, state) do
    rows = for key <- keys, is_binary(key), do: {{:key, key}, true}
    store(state, rows)
    {:reply, :ok, state}
  end

  def handle_call({:edges, edges}, _from, state) do
    rows =
      for {from, to} <- edges,
          is_binary(from) and is_binary(to),
          HighWire.FeedId.valid?(from) and HighWire.FeedId.valid?(to),
          do: {{:edge, from, to}, true}

    store(state, rows)
    {:reply, :ok, state}
  end

  def handle_call({:groups, groups}, _from, state) do
    rows =
      for {group, spates} <- groups, do: {{:group, group}, filter_spates(spates)}

    store(state, rows)
    {:reply, :ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.open?, do: close(state.dets)
    :ok
  end

  defp open?(path, dets) do
    File.mkdir_p!(Path.dirname(path))

    case :dets.open_file(dets, [
           {:file, String.to_charlist(path)},
           {:type, :set},
           {:keypos, 1},
           {:repair, true},
           {:access, :read_write}
         ]) do
      {:ok, ^dets} ->
        true

      {:error, reason} ->
        Logger.warning("contact cache: cannot open #{inspect(path)}: #{inspect(reason)}")
        false
    end
  rescue
    error ->
      Logger.warning("contact cache: cannot open #{inspect(path)}: #{Exception.message(error)}")
      false
  end

  # One fold builds all three answers, so a boot pays one walk of the
  # file rather than three.
  defp read(%{open?: false}), do: empty()

  defp read(%{dets: dets}) do
    :dets.foldl(
      fn
        {{:key, key}, _}, acc when is_binary(key) ->
          %{acc | keys: MapSet.put(acc.keys, key)}

        {{:edge, from, to}, _}, acc when is_binary(from) and is_binary(to) ->
          if HighWire.FeedId.valid?(from) and HighWire.FeedId.valid?(to) do
            %{acc | edges: MapSet.put(acc.edges, {from, to})}
          else
            acc
          end

        {{:group, group}, spates}, acc when is_list(spates) ->
          %{acc | groups: Map.put(acc.groups, group, filter_spates(spates))}

        _entry, acc ->
          acc
      end,
      empty(),
      dets
    )
  rescue
    ArgumentError -> empty()
  end

  defp filter_spates(spates) when is_list(spates) do
    Enum.map(spates, fn
      %{contacts: contacts} = spate when is_list(contacts) ->
        %{spate | contacts: Enum.filter(contacts, &HighWire.FeedId.valid?/1)}

      other ->
        other
    end)
  end

  defp filter_spates(spates), do: spates

  defp store(_state, []), do: :ok
  defp store(%{open?: false}, _rows), do: :ok

  defp store(%{dets: dets}, rows) do
    :dets.insert(dets, rows)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close(dets) do
    _ = :dets.close(dets)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # HighWire's read models live in the app home (profiles.dets,
  # thread-graph.dets); the engine's own files live under .ssberl.
  defp dets_path, do: Path.join(HighWire.home_dir(), "contacts.dets")
end
