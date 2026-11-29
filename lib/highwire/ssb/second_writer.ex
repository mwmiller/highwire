defmodule HighWire.SSB.SecondWriter do
  @moduledoc """
  Whether another client still holds the feed HighWire publishes.

  A feed has one writer. Two clients signing with one identity put
  different messages at the same sequence, and every peer keeps
  whichever it saw first: the fork is permanent, and nothing local
  repairs it. The way there is a migration — the JS store HighWire read
  at first run (`~/.ssb`) is still open in Patchwork or ssb-server, and
  both clients now write the same key.

  HighWire only ever reads that store, so a change to its flume log is
  another client appending to the feed this app signs. The baseline is
  the log as this install last saw it — kept beside the identity
  registry, not only in memory — so a store another client wrote while
  HighWire was closed is caught on the first publish of the next
  launch. Without that record the damage would be adopted as normal on
  boot, which is the one window the check used to miss. A publish asks
  again and refuses when the log has moved, naming the store so the
  reader can close that client or move the store aside.

  Only the same identity counts. A `~/.ssb` belonging to some other key
  writes a feed this app does not sign, and its history is none of this
  check's business — neither is a store that was never there.
  """

  use GenServer

  alias HighWire.SSB.{Import, Keys}

  @baseline "second-writer.json"

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  `:ok` when nothing else writes this feed, or
  `{:error, {:second_writer, path}}` when the JS store's log has grown
  since it was last read.
  """
  @spec check() :: :ok | {:error, {:second_writer, Path.t()}}
  def check do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :check)
    end
  end

  @impl true
  def init(_opts), do: {:ok, %{watch: nil}}

  @impl true
  def handle_call(:check, _from, state) do
    # A watch is taken on first use rather than at boot: the local
    # secret arrives with an import or an identity switch, and the
    # first publish is the first moment the question matters.
    case state.watch || watch() do
      nil ->
        {:reply, :ok, %{state | watch: nil}}

      watch ->
        check_watch(watch, state)
    end
  end

  defp check_watch(watch, state) do
    case switch(watch) do
      nil -> {:reply, :ok, %{state | watch: nil}}
      %{path: path} = watch -> verdict(watch, path, stat(path), state)
    end
  end

  # A publish can arrive after an identity switch or an import, so the
  # watch is re-taken when the local secret no longer names its feed.
  defp switch(watch) do
    case identity(Import.local_secret()) do
      {:ok, id} when id == watch.id -> watch
      _ -> watch()
    end
  end

  # The store is gone: whatever wrote it cannot fork this feed.
  defp verdict(_watch, _path, nil, state),
    do: {:reply, :ok, %{state | watch: nil}}

  # First look this session, measured against the state this install last
  # saw. A store that grew while HighWire was closed is the migration
  # this check exists for, so the baseline outlives the process. With no
  # record at all (a first run) the store as it stands now is all there
  # is to go on.
  defp verdict(%{fresh: true} = watch, path, current, state) do
    if current == (recorded(watch) || current) do
      {:reply, :ok, %{state | watch: remember(watch, current)}}
    else
      refuse(watch, path, current, state)
    end
  end

  defp verdict(watch, _path, current, state) when current == watch.stat,
    do: {:reply, :ok, %{state | watch: watch}}

  defp verdict(watch, path, current, state), do: refuse(watch, path, current, state)

  # One refusal per append. The question is whether the other client
  # wrote since this app last looked, so a store that did not move again
  # does not keep the reader out.
  defp refuse(watch, path, current, state),
    do: {:reply, {:error, {:second_writer, path}}, %{state | watch: remember(watch, current)}}

  # The store to watch, when it holds this install's identity and has a
  # log to grow. Anything else — no store, no local secret yet, a store
  # for a different key — answers nil.
  defp watch do
    with {:ok, ours} <- identity(Import.local_secret()),
         {:ok, theirs} <- identity(Import.js_secret()),
         true <- ours == theirs,
         path when is_binary(path) <- Import.log_path(),
         stat when not is_nil(stat) <- stat(path) do
      %{path: path, id: ours, stat: stat, fresh: true}
    else
      _ -> nil
    end
  end

  # -- the baseline --------------------------------------------------------

  # What this install last saw of a feed another client can write: the
  # log's size and mtime, per identity, beside the identity registry.
  # Not a secret — two integers and a path — so it needs no 0600.
  defp recorded(%{id: id, path: path}) do
    case Map.get(load_baselines(), id) do
      %{"path" => ^path, "size" => size, "mtime" => mtime}
      when is_integer(size) and is_integer(mtime) ->
        {size, mtime}

      _ ->
        nil
    end
  end

  # Also what a refusal records: the question is whether the other
  # client wrote since this app last looked, so a store already known to
  # have moved does not keep refusing on the next launch.
  defp remember(watch, {size, mtime}) do
    rows =
      Map.put(load_baselines(), watch.id, %{
        "path" => watch.path,
        "size" => size,
        "mtime" => mtime
      })

    save_baselines(rows)
    %{watch | stat: {size, mtime}, fresh: false}
  end

  defp baseline_path, do: Path.join(HighWire.home_dir(), @baseline)

  # A missing or unreadable record is simply no baseline: the next look
  # takes the store as it stands instead of failing the check.
  defp load_baselines do
    with {:ok, body} <- File.read(baseline_path()),
         {:ok, rows} when is_map(rows) <- Jason.decode(body) do
      rows
    else
      _ -> %{}
    end
  end

  defp save_baselines(rows) do
    path = baseline_path()
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(rows))
    File.rename!(tmp, path)
  rescue
    _ -> :ok
  end

  defp identity(path) do
    if File.regular?(path) do
      try do
        {:ok, Keys.load!(path).id}
      rescue
        _ -> :error
      end
    else
      :error
    end
  end

  defp stat(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{size: size, mtime: mtime}} -> {size, mtime}
      _ -> nil
    end
  end
end
