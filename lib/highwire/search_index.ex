defmodule HighWire.SearchIndex do
  @moduledoc """
  Durable background index of post content + metadata (author, text).
  Uses DETS for inter-session durability and lower RAM pressure.

  The backlog is crawled with `messagesByType "post"` paged on `gt` +
  `limit`, keyed on the engine's *received* time (the envelope's
  top-level `timestamp`). One request serves at most `@page` rows and
  `gt` compares strictly (`ts > gt`), so:

    * the engine omits rows whose message it cannot hydrate, so a
      delivered page shorter than `limit` does not prove the backlog is
      exhausted — only a request that delivers nothing does;
    * `gt` resumes one *below* the cursor — received timestamps are not
      unique, and a strict `>` at the boundary would silently skip the
      message's same-millisecond siblings (the primary key absorbs the
      overlap);
    * only then does the live tail open. The live stream's backlog
      snapshot is limit-capped too, so paging must finish before the
      tail opens or rows beyond the cap are lost forever.

  Queries run in a task under the app's TaskSupervisor and read DETS
  directly (`:dets.foldl`), so a search never queues behind crawl items
  in this process's mailbox. Records are inserted into DETS as they
  arrive — no staging batch — so a query task always sees them.

  A record holds the text once — the original, which is what the feed's
  snippet needs — and the query matches it with a case-insensitive
  literal, so the index carries no second, downcased copy of every text
  and author. Those copies were 194 MiB of a 420 MiB file: the same 264k
  records without them measure 225 MiB. Matching them with a plain byte
  search took ~0.43s per fold, matching the originals with `Regex` takes
  ~0.56s, and downcasing every record *per query* — the third option —
  took ~1.7s, which is why the copies existed at all.

  The pattern is `Regex.escape/1`d, so a query is never read as one, and
  compiled with `:unicode`, because a plain `:caseless` match folds ASCII
  only and would miss "CafÉ" and "Ünïcode". The query is matched raw
  rather than downcased first: `İstanbul` then finds the post that says
  `İstanbul`, which folding both sides does not. `:re` raises on a
  subject that is not valid UTF-8, so `put_item/6` stores only what
  `String.valid?/1` accepts — a field the engine sent that is not text is
  nothing to match or show, like a post with no text at all.

  The fold keeps just the newest `@max_hits` in a bounded set rather than
  collecting every match and sorting it after (measured ~2.6s against
  ~10s for "the", with the identical top `@max_hits`).
  """

  use GenServer
  require Logger

  alias HighWire.SSB.{Client, Keys, Sidecar}

  @table :highwire_search
  @status :highwire_search_status

  @max_hits 200
  @page 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The index's current state, for the header indicator:

    * `:connecting`    — dialling the engine (or between retries)
    * `{:crawling, n}` — backlog paging; `n` posts indexed this session
    * `:live`          — backlog done, live tail attached (up to date)
    * `:reconnecting`  — stream dropped; resumes from the checkpoint
    * `:disabled`      — engine off in config
    * `:unavailable`   — the DETS table could not be opened

  Read from an ETS snapshot rather than by calling the GenServer: during
  a backlog flood the mailbox holds thousands of crawl items and a call
  would wait behind all of them.
  """
  def status do
    case :ets.lookup(@status, :status) do
      [{:status, status}] -> status
      [] -> :connecting
    end
  rescue
    _ -> :connecting
  end

  @doc """
  Search whole-store index for q (async). Sends
  `{:search_results, q, hits}` to owner.

  Returns `:ok`, or `{:error, reason}` when the query task could not be
  started — the caller must not wait for an answer that is not coming.
  """
  @spec search(String.t(), pid()) :: :ok | {:error, term()}
  def search(q, owner) when is_binary(q) and is_pid(owner) do
    ql = String.trim(q)

    if ql == "" do
      send(owner, {:search_results, "", []})
      :ok
    else
      # start_child exits rather than answering when the supervisor is
      # gone, which is a failed search like any other to the caller.
      try do
        case Task.Supervisor.start_child(HighWire.TaskSupervisor, fn ->
               send(owner, {:search_results, ql, query(ql)})
             end) do
          {:ok, _pid} -> :ok
          {:error, reason} -> {:error, reason}
        end
      catch
        :exit, reason -> {:error, reason}
      end
    end
  end

  # Runs in a query task, never in the GenServer — a DETS fold over the
  # whole table is seconds of disk I/O and must not queue behind crawl
  # items in the index's mailbox. A closed table (open failed) answers
  # no matches rather than crashing the task, which would leave the
  # LiveView waiting on results forever.
  defp query(ql) do
    %{text: text, author: author, channel: channel} = parse(ql)

    # Escaped, so the words are a literal and never a pattern; `:unicode`,
    # because a plain `:caseless` folds ASCII only. The words go in raw —
    # downcasing them first would lose `İstanbul`.
    re = if text == "", do: nil, else: Regex.compile!(Regex.escape(text), "iu")
    want = %{re: re, author: author, channel: channel}

    :dets.foldl(&collect(&1, &2, want), :gb_sets.empty(), @table)
    |> :gb_sets.to_list()
    |> Enum.reverse()
    |> Enum.map(fn {ts, key, author, text} ->
      %{key: key, author: author, text: text, ts: ts}
    end)
  rescue
    e ->
      Logger.warning("[search_index] query #{inspect(ql)} failed: #{Exception.message(e)}")
      []
  catch
    kind, reason ->
      Logger.warning("[search_index] query #{inspect(ql)} failed: #{inspect({kind, reason})}")
      []
  end

  # The table holds one record layout: the original text and author, the
  # channel the post was filed under, and nothing else to match against.
  # Text and author are what `put_item/7` accepted as valid UTF-8, so
  # `:re` cannot raise on either.
  defp collect({key, author, text, ts, channel}, acc, want)
       when is_binary(key) and is_integer(ts) do
    if wanted?(want, author, text, channel) do
      cap_hits(:gb_sets.add_element({ts, key, author, text}, acc))
    else
      acc
    end
  end

  # Anything else is not a row this index can match; skipping it beats
  # taking the query task down.
  defp collect(_record, acc, _want), do: acc

  # Words, whose post it is, and where it was posted: a row answers all
  # three, and the two that were not asked for answer to anything.
  defp wanted?(%{re: re, author: author, channel: channel}, a, t, c) do
    author_ok?(author, a) and channel_ok?(channel, c) and text_ok?(re, t, a)
  end

  defp author_ok?(nil, _author), do: true

  defp author_ok?(want, author) when is_binary(author),
    do: String.contains?(String.downcase(author), want)

  defp author_ok?(_want, _author), do: false

  defp channel_ok?(nil, _channel), do: true
  defp channel_ok?(want, channel) when is_binary(channel), do: channel_name(channel) == want
  defp channel_ok?(_want, _channel), do: false

  defp text_ok?(nil, _text, _author), do: true

  defp text_ok?(re, text, author) do
    Regex.match?(re, text || "") or (is_binary(author) and Regex.match?(re, author))
  end

  # A query is words, optionally narrowed: `author:` (or `from:`) for
  # whose post it is, `channel:` for where it was posted. Whatever is
  # left is the text to match. The leading `@`, `~`, `#` or `/` a reader
  # might type is not part of the name, and names compare without case.
  defp parse(ql) do
    {author, channel, words} =
      ql
      |> String.split(~r/\s+/, trim: true)
      |> Enum.reduce({nil, nil, []}, &word/2)

    %{text: words |> Enum.reverse() |> Enum.join(" "), author: author, channel: channel}
  end

  defp word(text, acc) do
    case String.split(text, ":", parts: 2) do
      [field, value] when value != "" -> field(String.downcase(field), value, text, acc)
      _ -> keep(text, acc)
    end
  end

  defp field(name, value, _text, {_author, channel, words}) when name in ["author", "from"],
    do: {author_name(value), channel, words}

  defp field("channel", value, _text, {author, _channel, words}),
    do: {author, channel_name(value), words}

  # Anything else is a word of the query, colon and all.
  defp field(_name, _value, text, acc), do: keep(text, acc)

  defp keep(text, {author, channel, words}), do: {author, channel, [text | words]}

  defp author_name(value) do
    value
    |> String.trim_leading("@")
    |> String.trim_leading("~")
    |> String.downcase()
  end

  defp channel_name(value) do
    value
    |> String.trim_leading("#")
    |> String.trim_leading("/")
    |> String.downcase()
  end

  # The fold visits the table in key order, so nothing bounds it: keep
  # only the newest @max_hits. The tuple sorts by ts first (then the
  # unique key), so dropping the smallest reproduces "sort by ts
  # descending, take @max_hits" exactly — verified against the previous
  # implementation on the live index.
  defp cap_hits(set) do
    if :gb_sets.size(set) > @max_hits do
      {_oldest, set} = :gb_sets.take_smallest(set)
      set
    else
      set
    end
  end

  # What the query matches with `:re` must be valid UTF-8: PCRE raises on
  # a subject that is not, and one unreadable post must not take the
  # matching down. A field that is not text — or not valid text — is
  # nothing to match or show, the same as a post with no text at all.
  defp indexable(s) when is_binary(s) do
    if String.valid?(s), do: s, else: nil
  end

  defp indexable(_), do: nil

  @doc """
  Fold every indexed post into `acc`, as `{key, author, text, ts}`.

  The fold runs in the caller's process over the whole table, so a
  caller that can wait (a LiveView task) does; an index that never
  opened answers the starting accumulator instead of raising.
  """
  @spec fold_posts(acc, ({binary(), binary() | nil, binary() | nil, integer()}, acc -> acc)) ::
          acc
        when acc: term()
  def fold_posts(acc, fun) when is_function(fun, 2) do
    :dets.foldl(
      fn
        {key, _author, _text, ts, _channel} = row, acc when is_binary(key) and is_integer(ts) ->
          fun.(row, acc)

        _meta, acc ->
          acc
      end,
      acc,
      @table
    )
  rescue
    _ -> acc
  catch
    _, _ -> acc
  end

  @doc "Ingest a list of post maps (for tests/live tail)."
  def ingest(items) when is_list(items) do
    GenServer.cast(__MODULE__, {:ingest, items})
  end

  # The record gained a channel. Rows written without one can never
  # answer a channel query and there is no way to backfill them short of
  # re-reading the store, so an older table is dropped and crawled again:
  # the index is derived, and the store is the source.
  @schema 2

  defp migrate_layout do
    case :dets.lookup(@table, :schema) do
      [{:schema, @schema}] ->
        :ok

      _ ->
        :dets.delete_all_objects(@table)
        :dets.insert(@table, {:schema, @schema})
        :ok
    end
  end

  defp dets_path do
    Path.join(HighWire.home_dir(), "search.dets")
  end

  # The crawl position is the one thing the table stores besides rows, and
  # it is what `gt` resumes from after a restart. A table without one is
  # crawled from the top and refilled from the store.
  defp read_cursor do
    case :dets.lookup(@table, :meta) do
      [{:meta, cursor}] when is_integer(cursor) -> cursor
      _ -> 0
    end
  end

  defp write_cursor(cursor) do
    :dets.insert(@table, {:meta, cursor})
  end

  # The status snapshot lives in its own ETS table (created once per
  # incarnation, owner-only writes) so the LiveView header can poll it
  # without queuing behind the crawl's mailbox.
  defp ensure_status_table do
    case :ets.whereis(@status) do
      :undefined -> :ets.new(@status, [:named_table, :protected, read_concurrency: true])
      _tid -> :ok
    end
  end

  defp put_status(status) do
    :ets.insert(@status, {:status, status})
    :ok
  rescue
    _ -> :ok
  end

  defp open_dets(path) do
    case :dets.open_file(@table, [
           {:file, String.to_charlist(path)},
           {:type, :set},
           {:keypos, 1},
           {:repair, true},
           {:access, :read_write}
         ]) do
      {:ok, @table} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def init(opts) do
    # A dead engine must surface as a reconnect, not as a supervisor
    # restart of the index: the client is linked to us.
    Process.flag(:trap_exit, true)

    path = Keyword.get(opts, :path, dets_path())
    enabled? = Keyword.get(opts, :enabled?, Sidecar.enabled?())

    # Our own supervisor/owner: with trap_exit on, its exit signal
    # arrives as a message and must stop us, not be dropped. Ancestors
    # record a registered supervisor by name, so resolve that to the
    # pid its exit signal will come from.
    parent =
      case Process.get(:"$ancestors") do
        [p | _] when is_pid(p) -> p
        [name | _] when is_atom(name) -> Process.whereis(name)
        _ -> nil
      end

    base = %{
      path: path,
      enabled?: enabled?,
      parent: parent,
      cursor: 0,
      indexed: 0,
      client: nil,
      ref: nil,
      phase: :idle,
      page_count: 0,
      page_start_cursor: 0
    }

    ensure_status_table()

    case open_dets(path) do
      :ok ->
        migrate_layout()
        put_status(if enabled?, do: :connecting, else: :disabled)
        {:ok, %{base | cursor: read_cursor()}, {:continue, :maybe_connect}}

      {:error, reason} ->
        Logger.error("[search_index] failed to open dets #{inspect(path)}: #{inspect(reason)}")
        put_status(:unavailable)
        {:ok, %{base | enabled?: false}}
    end
  end

  defp start_client do
    secret = Path.join(HighWire.ssb_dir(), "secret")

    if File.exists?(secret) do
      keys = Keys.load!(secret)

      case Client.start_link(
             port: Sidecar.port(),
             remote_pk: keys.public,
             net_id: Base.decode64!(Sidecar.net_id()),
             keys: keys
           ) do
        {:ok, pid} -> pid
        {:error, _} -> nil
      end
    else
      nil
    end
  rescue
    _ -> nil
  end

  # `gt` in the engine is strict (`ts > gt`): resuming at the cursor
  # itself would skip any rows sharing the last message's millisecond.
  # Resume one behind and let the primary key absorb the overlap.
  defp resume_gt(cursor), do: cursor - 1

  defp open_backlog(client, gt) do
    case Client.stream(client, ["messagesByType"], [
           %{"type" => "post", "limit" => @page, "gt" => gt}
         ]) do
      {:ok, ref} -> ref
      {:error, _} -> nil
    end
  catch
    _, _ -> nil
  end

  defp open_live(client, gt) do
    case Client.stream(client, ["messagesByType"], [
           %{"type" => "post", "limit" => @page, "gt" => gt, "live" => true}
         ]) do
      {:ok, ref} -> ref
      {:error, _} -> nil
    end
  catch
    _, _ -> nil
  end

  defp stop_client(%{client: nil} = state), do: %{state | ref: nil, phase: :idle}

  defp stop_client(%{client: pid} = state) do
    try do
      # Bounded, unlike Client.stop/1's :infinity: a wedged client must
      # not hang a reconnect (or terminate/2) forever. A late exit from
      # a stop that timed out lands in the catch-all below.
      GenServer.stop(pid, :normal, 5_000)
    catch
      _, _ -> :ok
    end

    %{state | client: nil, ref: nil, phase: :idle}
  end

  defp put_item(state, key, author, text, channel, shown_ts, received_ts) do
    ts_int = if is_number(received_ts), do: trunc(received_ts), else: 0
    cursor = if ts_int > state.cursor, do: ts_int, else: state.cursor
    shown = if is_number(shown_ts), do: trunc(shown_ts), else: ts_int

    :dets.insert(@table, {key, indexable(author), indexable(text), shown, indexable(channel)})
    state = %{state | cursor: cursor, indexed: state.indexed + 1}
    maybe_write_cursor(state)
    state
  end

  # `get_in/2` raises when an intermediate value is not a map — a message
  # whose content is a boxed string, say. That would take the index down
  # mid-crawl and the restart would re-crawl into the same record
  # forever, so an unreadable field is simply nothing to index.
  defp field(value, path) do
    Enum.reduce_while(path, value, fn key, acc ->
      case acc do
        %{} = map -> {:cont, Map.get(map, key)}
        _ -> {:halt, nil}
      end
    end)
  end

  # The envelope's timestamp is when the engine *received* the message — a
  # bulk import stamps thousands with the same instant — so a result list
  # dated by it reads as one day repeated. What a reader means by "when was
  # this posted" is the author's claimed time in `value.timestamp`; it only
  # falls back to the received time when the message carries none. The
  # cursor still follows the received time: that is the only order the
  # engine pages in.
  defp authored_ts(v) do
    case v do
      %{"timestamp" => t} when is_number(t) -> t
      _ -> nil
    end
  end

  # The cursor rides along with every live-tail item (rare — cheap) and
  # every 1000th backlog item. A crash re-pages at most that far, and
  # re-paging is idempotent thanks to the primary key. The same
  # checkpoints refresh the indicator's running count.
  defp maybe_write_cursor(%{phase: :live, cursor: cursor}), do: write_cursor(cursor)

  defp maybe_write_cursor(%{indexed: n, cursor: cursor} = state)
       when is_integer(n) and rem(n, 1000) == 0 do
    write_cursor(cursor)
    put_status({:crawling, state.indexed})
  end

  defp maybe_write_cursor(_state), do: :ok

  @impl true
  def handle_cast({:ingest, items}, state) do
    state =
      Enum.reduce(items, state, fn
        %{"key" => k, "value" => v, "timestamp" => ts}, st ->
          author = field(v, ["author"])
          text = field(v, ["content", "text"])
          channel = field(v, ["content", "channel"])
          put_item(st, k, author, text, channel, authored_ts(v) || ts, ts)

        %{"key" => k, "author" => a, "text" => t, "ts" => ts}, st ->
          put_item(st, k, a, t, nil, ts, ts)

        _, st ->
          st
      end)

    write_cursor(state.cursor)
    {:noreply, state}
  end

  @impl true
  def handle_info(:connect, %{enabled?: true} = state) do
    {:noreply, state |> stop_client() |> connect()}
  end

  def handle_info(:connect, %{enabled?: false} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({Client, ref, {:item, item}}, %{ref: ref} = state) do
    state = %{state | page_count: state.page_count + 1}

    state =
      case item do
        %{"key" => k, "value" => v, "timestamp" => ts} ->
          author = field(v, ["author"])
          text = field(v, ["content", "text"])
          channel = field(v, ["content", "channel"])
          put_item(state, k, author, text, channel, authored_ts(v) || ts, ts)

        # A live stream parks a {sync: true} sentinel between its
        # backlog snapshot and the tail; it carries no message.
        _ ->
          state
      end

    {:noreply, state}
  end

  def handle_info({Client, ref, :done}, %{ref: ref, phase: :backlog, client: client} = state) do
    case next_backlog_step(state) do
      :live ->
        # An empty page: the backlog is exhausted. Checkpoint, then tail.
        write_cursor(state.cursor)
        open_live_stream(state)

      {:page, gt} ->
        case open_backlog(client, gt) do
          nil -> reconnect_soon(state, 5_000)
          ref2 -> {:noreply, begin_stream(state, ref2, :backlog)}
        end
    end
  end

  # The live tail ends with the stream (engine restart, socket loss).
  # Caught up is not forever — re-dial on a slow cadence; the reconnect
  # pages from the stored cursor, so nothing between then and now is
  # lost.
  def handle_info({Client, ref, :done}, %{ref: ref} = state) do
    write_cursor(state.cursor)
    reconnect_soon(stop_client(state), 60_000)
  end

  def handle_info({Client, ref, {:error, e}}, %{ref: ref} = state) do
    Logger.warning("[search_index] stream error: #{inspect(e)}; retrying backlog in 5s")
    write_cursor(state.cursor)
    reconnect_soon(stop_client(state), 5_000)
  end

  # The supervisor/owner is stopping us: trap_exit turned its exit
  # signal into a message, and ignoring it would burn the whole
  # shutdown timeout and get us brutally killed without terminate/2.
  def handle_info({:EXIT, parent, reason}, %{parent: parent} = state) when is_pid(parent) do
    {:stop, reason, state}
  end

  # The client is linked to us; with trap_exit on, a dead engine lands
  # here instead of taking the index down with it.
  def handle_info({:EXIT, pid, reason}, %{client: pid} = state) do
    Logger.warning("[search_index] client exited: #{inspect(reason)}; reconnecting in 5s")
    put_status(:reconnecting)
    Process.send_after(self(), :connect, 5_000)
    {:noreply, %{state | client: nil, ref: nil, phase: :idle}}
  end

  # Stale messages from a stream we have already swapped out (or any
  # other stray send): the ref no longer matches, so they are dropped.
  def handle_info(_msg, state), do: {:noreply, state}

  # What a finished backlog page means. The delivered count cannot stand
  # in for "the engine had nothing more": rows whose message cannot be
  # hydrated are omitted (not sent as nulls), so a limit-sized read can
  # deliver fewer frames than it served. A short page is therefore not
  # proof of exhaustion — only an empty one is.
  @doc false
  def next_backlog_step(%{page_count: 0}), do: :live

  def next_backlog_step(%{cursor: cursor, page_start_cursor: start}) when cursor > start,
    do: {:page, cursor - 1}

  # Rows arrived but none moved the cursor: a wall of rows sharing one
  # received millisecond. Re-reading behind it would serve the same page
  # forever, so step strictly past the wall. (A single millisecond
  # holding more than a page of posts — far beyond anything this store
  # has — would lose its overflow here; the strict read is the only way
  # forward. A bulk import stamps thousands of messages with the same
  # received instant, so a large import can hit this: the overflow is
  # dropped from the search index, and the gap shows up as posts that
  # search does not find. Log it so a large import's missing results are
  # not a silent surprise.)
  def next_backlog_step(%{cursor: cursor, page_count: pc} = state)
      when pc > 0 and state.page_start_cursor == cursor do
    Logger.warning(
      "[search_index] backlog page delivered #{pc} rows without advancing the cursor " <>
        "— a wall of same-timestamp posts; overflow beyond the page is not indexed"
    )

    {:page, cursor}
  end

  def next_backlog_step(%{cursor: cursor}), do: {:page, cursor}

  # Opening a stream is the one signal we have for where the crawl
  # stands: backlog open → counting, live open → caught up.
  defp begin_stream(state, ref, phase) do
    state = %{state | ref: ref, phase: phase, page_count: 0, page_start_cursor: state.cursor}
    put_status(if phase == :live, do: :live, else: {:crawling, state.indexed})
    state
  end

  defp open_live_stream(%{client: client} = state) do
    case open_live(client, resume_gt(state.cursor)) do
      nil -> reconnect_soon(state, 5_000)
      ref -> {:noreply, begin_stream(state, ref, :live)}
    end
  end

  defp reconnect_soon(state, ms) do
    put_status(:reconnecting)
    Process.send_after(self(), :connect, ms)
    {:noreply, %{state | ref: nil, phase: :idle}}
  end

  @impl true
  def handle_continue(:maybe_connect, %{enabled?: true} = state) do
    send(self(), :connect)
    {:noreply, state}
  end

  def handle_continue(:maybe_connect, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    write_cursor(state.cursor)
    stop_client(state)
    :dets.close(@table)
    :ok
  rescue
    _ -> :ok
  end

  # The sidecar answers with its port before the engine it spawned can
  # take a request. Dialling into that window is refused at the socket,
  # and an engine that is listening but not up answers "method not
  # found" — neither is a failure worth logging once per two seconds.
  defp connect(state) do
    if Sidecar.status() == :ready do
      connect_ready(state)
    else
      retry_connect(state)
    end
  end

  defp connect_ready(state) do
    case start_client() do
      nil ->
        Logger.warning("[search_index] could not start SSB client; retrying in 2s")
        retry_connect(state)

      client ->
        state = %{state | client: client}
        open_backlog_or_retry(state)
    end
  end

  defp open_backlog_or_retry(state) do
    case open_backlog(state.client, resume_gt(state.cursor)) do
      nil ->
        Logger.warning("[search_index] could not open backlog stream; retrying in 2s")
        state |> stop_client() |> retry_connect()

      ref ->
        begin_stream(state, ref, :backlog)
    end
  end

  defp retry_connect(state) do
    put_status(:connecting)
    Process.send_after(self(), :connect, 2_000)
    state
  end
end
