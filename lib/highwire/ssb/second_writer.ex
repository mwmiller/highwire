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
  the log as it stood when the sidecar booted; a publish asks again and
  refuses when it has moved, naming the store so the reader can close
  that client or move the store aside.

  Only the same identity counts. A `~/.ssb` belonging to some other key
  writes a feed this app does not sign, and its history is none of this
  check's business — neither is a store that was never there.
  """

  use GenServer

  alias HighWire.SSB.{Import, Keys}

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
    watch =
      case identity(Import.local_secret()) do
        {:ok, id} when id == watch.id -> watch
        _ -> watch()
      end

    case watch do
      nil ->
        {:reply, :ok, %{state | watch: nil}}

      %{path: path} = watch ->
        current = stat(path)

        cond do
          # The store is gone: whatever wrote it cannot fork this feed.
          current == nil ->
            {:reply, :ok, %{state | watch: nil}}

          current == watch.stat ->
            {:reply, :ok, %{state | watch: watch}}

          true ->
            # One refusal per append. The question is whether the other
            # client wrote since this app last looked, so a store that
            # did not move again does not keep the reader out.
            {:reply, {:error, {:second_writer, path}}, %{state | watch: %{watch | stat: current}}}
        end
    end
  end

  # The store to watch, when it holds this install's identity and has a
  # log to grow. Anything else — no store, no local secret yet, a store
  # for a different key — answers nil.
  defp watch do
    with {:ok, ours} <- identity(Import.local_secret()),
         {:ok, theirs} <- identity(Import.js_secret()),
         true <- ours == theirs,
         path when is_binary(path) <- Import.log_path(),
         stat when not is_nil(stat) <- stat(path) do
      %{path: path, id: ours, stat: stat}
    else
      _ -> nil
    end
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
