defmodule HighWire.Timeline do
  @moduledoc """
  Builds the home timeline from the sidecar: whoami → the account's
  follow list (`patchwork.contacts.stateStream`) → one
  `createHistoryStream` per followed feed, merged newest-first.

  Ordering follows Patchwork/Poncho Wonky's `publicFeed.roots`:

    * messages resolve to their thread root (posts → `content.root`,
      abouts → `content.about` when it is a message id)
    * one row per thread, positioned at the thread's **latest activity**
      ("bump") — replies push old threads back to the top
    * votes (likes) never create rows and never bump; they only add to
      like counts inside their thread
    * contact (follow/block) messages collapse into one row per author
      per direction — who they followed, who they blocked, who they let
      go — positioned at the author's latest edit of that kind
    * event messages of a type the views cannot name collapse into one
      row per author per family per spate — a run in one sitting, opened
      by the same cooloff — so a burst reads as one line
    * timestamps are clamped to now (Poncho's `min(arrival, claimed)`
      future-dated guard; arrival time itself is not exposed over muxrpc)

  Messages are broadcast on the PubSub topic `timeline` as
  `{HighWire.Timeline, :updated, payload}` whenever a full pass
  completes; LiveViews also read the current snapshot synchronously.
  The payload is a map:

    * `:feed`         — activity-ordered rows (threads/posts/contacts/events),
                        capped at 200; each row carries `:kind`, `:msg`,
                        `:activity`, `:participants`, `:replies`, `:likes`,
                        `:recent` (newest replies) and `:self?`
    * `:messages`     — flat newest-first list (order-of-arrival view),
                        capped at 200
    * `:like_counts`  — `%{message_key => n}` from vote messages
    * `:likes_by`     — `%{message_key => [author_id]}` the positive
                        voters per target, most recent voter first
    * `:index`        — `%{message_key => author_id}` for the full pass
    * `:follows`      — the account's follow list (includes self)
    * `:blocked`      — the feeds the account blocks (never self)
    * `:self_id`      — the account's own feed id
    * `:profiles`     — `%{feed_id => %{name, image}}` for every feed on
                        screen (participants + follows), resolved through
                        the sidecar's `patchwork.profile.avatar`
                        (ssb-social-index semantics: the viewer's own
                        assignment, then the feed's self-assignment, then
                        plurality); `image` is the raw `&…sha256` ref —
                        `HighWire.Blob.url/1` turns it into `/blob/<hex>`
    * `:blob_rev`     — monotonically increasing image revision: bumped
                        whenever the sidecar's `blobs.ls` live tail
                        reports newly stored blobs, so LiveViews re-render
                        image URLs with a fresh `?v=` and the browser
                        refetches placeholders that have since become real

  Runs in `:disabled` state when the sidecar is off (tests).
  """

  use GenServer

  require Logger

  alias HighWire.Backgammon
  alias HighWire.Blob
  alias HighWire.BlobAccess
  alias HighWire.Chess
  alias HighWire.ContactCache
  alias HighWire.Contacts
  alias HighWire.CountWords
  alias HighWire.FeedId

  alias HighWire.SSB.{
    Client,
    FeedAudit,
    Identities,
    Keys,
    MessageIndex,
    PrivateBox,
    Profile,
    Relations,
    SecondWriter,
    Sidecar
  }

  alias HighWire.Suggester
  alias HighWire.ThreadGraph
  alias HighWire.TimelineCache
  alias HighWireWeb.MessageText

  @topic "timeline"
  @gossip "gossip"

  # Game backfill: every node that ever saw a game files it on the live
  # latest tail, but a tail only carries what lands while it is open. A
  # game that was in flight while this node was off does not arrive here
  # unless a peer's later post reposts it into the window — which a
  # challenge-matching player almost never does. So the timeline opens one
  # store-wide backgammon drain per boot, walks the backlog once, then
  # keeps the tail open for any new challenge or move. The cursor is the
  # same kind the tombstone and edit drains use, so a restart catches up
  # only on what arrived since.
  @backgammon_type "backgammon/*"

  # Chess needs the same walk for the same reason, and its own cursor: the
  # two games land in different stores, and a shared cursor would let one
  # game's backlog hide the other's.
  #
  # The network's chess has distinct types (chess_invite,
  # chess_invite_accept, chess_move, chess_game_end), and one early client
  # published the same four under an `ssb_` prefix, so each type is a drain
  # of its own. `chess/*` is this node's namespace, where every name
  # (challenge, accept, move, resign, withdraw) shares a single drain.
  @chess_types ~w(chess_invite chess_invite_accept chess_move chess_game_end)
  @chess_aliases Enum.map(@chess_types, &("ssb_" <> &1))

  # This node's own namespace, one stream per message name. The engine has no
  # wildcard `messagesByType`, so asking for `chess/*` asked for a type nothing
  # is published under: every game played here was invisible to the room by the
  # same token that filled it with 2018's network games. Kept in step with
  # `HighWire.Chess.Game.names/0` by the drain test.
  @chess_local_types ~w(chess/challenge chess/accept chess/move chess/resign chess/withdraw)

  @chess_sources @chess_local_types ++ @chess_types ++ @chess_aliases

  # First-paint: once this many feed streams have reported, broadcast
  # what has arrived instead of waiting for every stream (up to 400).
  @first_paint_feeds 40

  # How many hops up the `content.root` chain the thread-root walk will
  # take before giving up and seating what it has. A reply's root normally
  # IS the thread head, and a fork's root is its parent reply — one or two
  # hops. Anything this deep is either a malformed chain or a hostile one
  # built to fan out remote `get`s on every open, so the walk stops here
  # and the deepest message reached heads the row instead.
  @thread_root_depth 32

  # A reply can land in the window without the post it answers: the
  # per-feed streams carry each feed's recent history only, and a peer may
  # answer a conversation older than that. The row then reads "the post
  # this replies to isn't shown here", and the tab draws the reply beside
  # the loaded thread instead of inside it. So the fold fetches the
  # missing chain up to the thread's head — the same `get` the post viewer
  # walks with — and keeps the fetched bodies in the window. The budget
  # bounds one finalize: a deeper chain continues on the next pass rather
  # than fanning out remote reads in front of a live item.
  @adopt_messages 3
  @adopt_timeout 1_500

  # Fetched heads ride the window from then on, so a reload does not
  # forget a conversation it just rebuilt. Bounded: only a gap adopts and
  # the bodies are small, but a long session could meet many.
  @adopted_cap 200

  # Keys whose fetch came back empty. A parent the store does not hold is
  # not re-asked on every finalize — that would put a timeout in front of
  # each live item for nothing. The set resets when the window reopens, so
  # a later reload gets one more look.
  @adopt_tried_cap 5_000

  # How many resolved roots the thread graph keeps. Message bodies age out
  # of the window; the one-line skeleton that says which conversation they
  # belonged to does not need to. Past this, the graph is rebuilt from the
  # window rather than grown forever.
  @thread_graph_cap 20_000

  # Store-wide contact drain: a completed pass is not repeated on the
  # next reload — only after this long (the per-feed window already
  # carries recent follows; the drain back-fills old follow rows).
  #
  # Every recurring period here is a prime number of its unit — seconds,
  # or minutes at this scale. Unequal primes drift apart, so no two
  # heartbeats (this one, the 11s network poll, the 7s UI tick, the 127s
  # reload) keep meeting at the same instant and stacking their work.
  @drain_refresh_ms :timer.minutes(13)

  # Contact drain items folded at a time. The pass reads the whole contact
  # table — 200k messages on a long-lived store — and holding all of them
  # until the stream ended cost about a gigabyte of process memory before
  # anything merged. A batch is folded as it fills, so the buffer never
  # grows past this and the edges exist as the pass arrives.
  @contact_batch 500

  # The reload heartbeat re-opens the per-feed window (createHistoryStream
  # per followed feed). Each stream makes the engine fold that feed's log,
  # so a short interval is a periodic full scan of every followed feed —
  # the engine's CPU burn when this ran every 13s.
  #
  # The common paths do not wait it out: a publish calls reload_soon/1,
  # and a peer's new post or reply arrives on the patchwork.publicFeed.latest
  # tail (open_latest/1) the moment the engine ingests it. What is left for
  # this timer is the rare append the tail never carries — a vote, which
  # never bumps a thread — so it bounds that staleness and can be long.
  # A dropped tail is not one of them: that recovers on its own event,
  # see @latest_retry_ms.
  #
  # 127 — prime, so the heartbeat never lands with the 11s poll or the
  # 7s UI tick.
  @reload_ms :timer.seconds(127)

  # How long a legacy tail must be quiet before its pass counts as done.

  # How long to wait before reopening the append tail after it drops.
  # The heartbeat above is a freshness bound, not a watchdog: waiting for
  # it would leave the timeline frozen — no peer's post arriving at all,
  # with nothing on screen to explain it — for up to @reload_ms. The
  # first retry is quick because a drop is usually transient, then each
  # attempt that still finds no tail doubles the delay up to the cap, so
  # an engine that refuses the stream is polled gently rather than
  # hammered.
  @latest_retry_ms 1_000
  @latest_retry_max_ms 30_000

  # Every publish is settled by the engine's own word on it, never by a
  # clock. The message waits here with the caller that asked, leaving the
  # Timeline free to read pages meanwhile: a publish signs and appends
  # inside the engine, and its store has one writer — held for as long as a
  # boot-time view catch-up runs. A measured publish answered about 10s
  # late, after the reply it named was already in the store, so no clock
  # may call a slow store a failed reply.

  # The long stop, for an engine that stays up and never answers. The page
  # is then told the store did not answer, not that the reply failed.
  @publish_wait_ms 120_000

  # A dropped connection fails every stream on it at once, and a reload
  # window opens one createHistoryStream per followed feed — hundreds. The
  # drop is logged once per this window; each stream still clears its ref.
  @drop_log_ms 5_000

  # How often the last complete payload is written for the next session.
  # A busy reload rebuilds the payload more often than a restart can use
  # it, and the write is the whole feed; the rows on disk are the ones a
  # session closed on, so a little staleness costs nothing.
  @cache_interval_ms :timer.seconds(10)

  # After a rail refresh the Suggester may serve a prefetched set at
  # once or finish a background ranking in a second or two; the sync
  # samples just long enough to catch either without waiting for the
  # 11s network poll (25 x 400ms), then gives up — the poll still
  # delivers anything slower.
  @suggestions_sync_ms 400
  @suggestions_sync_tries 25

  # A spate of contact edits — one client session's worth of follows or
  # blocks — ends when the author stops for this long. Patchwork-style
  # clients publish one message per change, so a handful of clicks reads
  # as one action; the cooloff opens the next line. Spates chain, so a
  # session that keeps clicking never splits just because it outran the
  # cooloff. 19 — prime, and apart from the event cooloff below.
  @contact_cooloff_ms :timer.minutes(19)

  # Event messages of a type the views cannot name — movieclub/new,
  # chess_move, the long tail — follow the same shape: one client session
  # emits several at once. They collapse into spates on the same cooloff,
  # so a burst reads as one line instead of a wall of "sent a … message"
  # rows. 23 — prime, and distinct from the contact cooloff, so the two
  # spates never end at the same moment.
  @other_cooloff_ms :timer.minutes(23)

  # How long a thread open holds the page for the engine's thread view.
  # The view is built on first ask: measured at 124ms for a 27-reply
  # thread on a 3.2k-message window, and 1-8ms once warm. A view slower
  # than this is not worth the wait when the window already carries the
  # thread — its replies seat now, and the next open gets the finished
  # view. A thread the window knows nothing about is different: the view
  # is the only copy of its replies, so it keeps a longer wait.
  @thread_view_wait_ms 500
  @thread_view_wait_unknown_ms 2_000

  # One page of a roots-shaped view — a profile's feed, a tab. The engine
  # honors this; the reader bounds itself to it too, whether that is the
  # drain running inside the Timeline's GenServer call or a page read
  # outside one.
  #
  # A profile opens on a small page: the first look is for a sense of the
  # person, not their whole history, and the cursor carries the reader
  # into more when they scroll for it. A page the engine fills sooner is
  # an answer sooner — the caller's call is held only until the rows
  # land, and seven of them land well before sixty would.
  @profile_page 7
  @roots_page 30

  # How long a page waits for rows the shared connection is still
  # carrying — a profile's, or a feed tab's. The heartbeat's reload opens
  # hundreds of streams on that one connection, and this page's own rows
  # queue behind them: on a busy connection they have been measured
  # landing up to eight seconds after the ask, past the two-second quiet
  # window the page read used to give up on. The wait stays under the
  # fifteen seconds the caller holds the call for, so the answer always
  # beats the caller's own give-up.
  @page_wait_ms 10_000

  def topic, do: @topic

  @doc "PubSub topic for gossip events — the live connection set changing."
  @spec gossip_topic() :: binary()
  def gossip_topic, do: @gossip

  @doc "The store-wide backgammon type used by the backfill drain."
  def backgammon_type, do: @backgammon_type

  @doc "The store-wide chess type used by the backfill drain."
  def chess_type, do: @chess_types |> List.first()

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec set_activity(pid(), boolean()) :: :ok
  def set_activity(pid, active?) when is_pid(pid) and is_boolean(active?) do
    GenServer.cast(__MODULE__, {:set_activity, pid, active?})
  end

  @doc """
  Ask the Suggester for a fresh "Whom to follow" set. Ranking is
  off-process and its rows land asynchronously, so this arms a short
  sync that rebroadcasts the payload when they move instead of
  leaving the rail waiting for the next network poll.
  """
  @spec refresh_suggestions() :: :ok
  def refresh_suggestions, do: GenServer.cast(__MODULE__, :refresh_suggestions)

  @doc "Take a new sidebar contacts draw and keep it in the cached screen."
  @spec shuffle_contacts() :: [binary()]
  def shuffle_contacts do
    case Process.whereis(__MODULE__) do
      nil -> []
      pid -> GenServer.call(pid, :shuffle_contacts, 5_000)
    end
  catch
    :exit, _ -> []
  end

  @spec snapshot() :: {:ok | :loading | :connecting | :disabled | :down, map()}
  def snapshot do
    case Process.whereis(__MODULE__) do
      nil -> {:disabled, empty_payload()}
      pid -> snapshot(pid)
    end
  end

  # Split out so a test can drive the timeout against a process that
  # never answers, without suspending the live timeline every other
  # caller shares.
  @doc false
  @spec snapshot(pid()) :: {:ok | :loading | :connecting | :disabled | :down, map()}
  def snapshot(pid) when is_pid(pid) do
    GenServer.call(pid, :snapshot, 500)
  catch
    # The 500ms budget is meant to lose a race with a reload, not to
    # crash the caller: every mount reads this, and a reload that
    # overruns would otherwise take the LiveView down with it. ":loading"
    # is the honest answer — the process is alive, mid-payload — and the
    # broadcast that ends the reload fills the view in.
    :exit, _ -> {:loading, empty_payload()}
  end

  @doc """
  Live health probes for the diagnostics page — one per engine view the
  timeline depends on, plus the sidecar and the local window.

  Runs in the timeline process so it reuses the authenticated client, and
  returns a map with a `:probes` list (one entry per check, `:ok` /
  `:warn` / `:fail` with a human note) and top-level `:sidecar` and
  `:window` summaries. `:disabled` when the timeline is not running.
  """
  @spec diagnose() :: map()
  def diagnose do
    case Process.whereis(__MODULE__) do
      nil -> %{sidecar: Sidecar.status(), window: nil, probes: []}
      pid -> GenServer.call(pid, :diagnose, 15_000)
    end
  catch
    :exit, _ -> %{sidecar: Sidecar.status(), window: nil, probes: []}
  end

  @doc """
  The sidecar's connection report — live peer ids, dialer state,
  candidate counts, recent dial attempts — merged with the
  `admin.peers.known` address book under `"knownPeers"`, or nil when
  the engine is down (or erlbutt predates the RPCs).

  `gossip.peers` is one report; erlbutt builds without it fall back to
  assembling the same dashboard out of `admin.dialer.status` +
  `admin.peers.connected` (candidate counts and dial history then come
  back as absent/empty — they wait for the upstream `gossip.peers`
  batch). Polled every 11s by the server; the /network dashboard reads
  it synchronously.
  """
  @spec network() :: map() | nil
  def network do
    case Process.whereis(__MODULE__) do
      nil ->
        nil

      pid ->
        try do
          GenServer.call(pid, :network, 3_000)
        catch
          :exit, _ -> nil
        end
    end
  end

  @doc """
  The connected-peer count from the last network poll, read without
  asking this process.

  Every page mount puts this in the rail's badge. Asking for the whole
  network report there made each page wait behind a poll — seconds of
  RPC — for a single number, so the badge reads what the poll left
  behind and the gossip event corrects it when peers move.
  """
  @spec connection_count() :: non_neg_integer()
  def connection_count, do: :persistent_term.get({__MODULE__, :connection_count}, 0)

  @doc false
  def cache_connections(%{"connections" => connections}) when is_list(connections) do
    :persistent_term.put({__MODULE__, :connection_count}, length(connections))
  end

  def cache_connections(_), do: :ok

  @doc """
  How recently the engine reported network activity — the timestamps of
  the last network and gossip events and `active?` when the network one
  is still inside the 2.5s window the header's indicator rides.

  Every bump is also pushed on the timeline PubSub topic as
  `{HighWire.Timeline, :transfer, status}`, so a live view tracks the
  window without polling it.
  """
  @spec transfer_status() :: %{
          last_net_at: integer() | nil,
          last_gossip_at: integer() | nil,
          active?: boolean()
        }
  def transfer_status do
    case Process.whereis(__MODULE__) do
      nil ->
        %{last_net_at: nil, last_gossip_at: nil, active?: false}

      pid ->
        try do
          GenServer.call(pid, :transfer_status, 3_000)
        catch
          :exit, _ -> %{last_net_at: nil, last_gossip_at: nil, active?: false}
        end
    end
  end

  @doc """
  The locally cached per-peer recency hints (`last_connected_at`,
  `last_activity_at`, `last_seen_at`) keyed by peer id or address.

  Purely a UI hint — the engine's report stays authoritative — but it
  is what lets the constellation distinguish peers it has heard from
  from entries it only knows by name. `%{}` when the timeline is down.
  """
  @spec peer_meta() :: map()
  def peer_meta do
    case Process.whereis(__MODULE__) do
      nil ->
        %{}

      pid ->
        try do
          GenServer.call(pid, :peer_meta, 3_000)
        catch
          :exit, _ -> %{}
        end
    end
  end

  @doc """
  The viewer's own facts — `%{status, self_id, follows, blocked, blob_rev}`
  — as one small read.

  A page that shows a thread or a profile needs the viewer's identity,
  who they follow and block, and the blob revision; it does not need the
  feed, the flat message list or the index. Reading those off the whole
  payload shipped a store-sized map to every such mount, so this answers
  the question actually asked. `:disabled` when the timeline is down.
  """
  @spec viewer() :: %{
          status: atom(),
          self_id: binary() | nil,
          follows: [binary()],
          blocked: [binary()],
          blob_rev: integer()
        }
  def viewer do
    case Process.whereis(__MODULE__) do
      nil ->
        %{status: :disabled, self_id: nil, follows: [], blocked: [], blob_rev: 0}

      pid ->
        try do
          GenServer.call(pid, :viewer, 1_000)
        catch
          :exit, _ -> %{status: :loading, self_id: nil, follows: [], blocked: [], blob_rev: 0}
        end
    end
  end

  @doc """
  A feed's profile card — `%{name, image, description}` — read straight
  from the `HighWire.SSB.Profile` read model, or nil while nothing has
  resolved that feed.

  No Timeline call: the read model is public ETS, written by the payload
  broadcast (name, image) and the store-wide about drain (name,
  description), so the profile page reads it in its own process without
  queueing behind the Timeline's mailbox or waiting on a sidecar
  round-trip. The timeline itself bulk-fetches only name/image via the
  payload's `:profiles`.
  """
  @spec profile(binary()) ::
          %{name: binary() | nil, image: binary() | nil, description: binary() | nil} | nil
  def profile(id) when is_binary(id), do: Profile.get(id)

  def profile(_), do: nil

  @doc """
  Ask the Timeline to ensure profiles exist for these ids.

  The payload only covers window participants and follows, so views
  rendering rows outside that set — cursor pages, contact chips,
  likers — call this for whatever they are about to show. Ids are
  parked in `profile_wants` and picked up by the next fetch cycle
  (immediately when a fetch is idle and the engine is up), retried
  until they land, and cleared once fetched.
  """
  @spec ensure_profiles([binary()]) :: :ok
  def ensure_profiles(ids) when is_list(ids) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:ensure_profiles, ids})
    end
  end

  @doc """
  Ask the sidecar to want these blobs from peers.

  One-shot: nothing is stored here. Views that show posts outside the
  feed window — an open thread, a profile page, a cursor page — call
  this for the blob refs their bodies name. Refs already on disk are
  skipped; the engine keeps each want durably.
  """
  @spec want_blobs([binary()]) :: :ok
  def want_blobs(refs) when is_list(refs) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:want_blobs, refs})
    end
  end

  @doc """
  One page of an identity's threads (`patchwork.profile.roots`), newest
  root published first — used by the profile page so its feed scrolls
  without bound instead of stopping at a fixed window, in chronological
  order rather than the other tabs' activity order. Rows are the raw
  root items (root content plus reply totals); non-post roots are the
  caller's to filter.

  `resume` is the cursor from the previous page's marker. Returns
  `%{rows, resume, more}` where `more` says another page exists.
  """
  @spec profile_feed(binary(), integer() | nil) ::
          {:ok, %{rows: [map()], resume: integer() | nil, more: boolean()}}
          | {:error, :offline | :timeout | :failed}
  def profile_feed(id, resume \\ nil) when is_binary(id) do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, :offline}

      pid ->
        try do
          case GenServer.call(pid, {:profile_feed, id, resume}, 15_000) do
            {:error, _reason} = error -> error
            page -> {:ok, page}
          end
        catch
          :exit, _ -> {:error, :timeout}
        end
    end
  end

  @doc """
  One page of Patchwork's private feed: threads the account can decrypt,
  newest activity first. Rows are shaped like feed rows (decrypted
  content — the view ships metadata plus a fresh decrypt, never stored
  plaintext).

  `resume` is the cursor from the previous page's marker. Returns
  `%{rows, resume, more}` where `more` says another page exists.
  """
  @spec private_feed(integer() | nil) :: %{
          rows: [map()],
          resume: integer() | nil,
          more: boolean()
        }
  def private_feed(resume \\ nil) do
    case feed(:private, resume) do
      {:ok, page} -> page
      {:error, _reason} -> empty_page()
    end
  end

  @doc """
  One page of a timeline feed tab: the engine's paged thread-root view
  for the tab — `patchwork.<Feed>.roots`, newest activity first — so
  every tab pages without bound. Views: `:public`, `:private`,
  `:participating`, `:profile` (this account's roots) and `:mentions`.

  `resume` is the cursor from the previous page's marker. Returns
  `{:ok, %{rows, resume, more}}`; rows are shaped like feed rows. Returns
  `{:error, reason}` when the page could not be fetched: `:offline` (the
  timeline isn't running or has no engine behind it), `:failed` (the
  stream or view refused, or raised on the way), `:timeout` (the engine
  did not answer in time) — a page that never arrived is not an empty
  final page, and the caller has to be able to tell the two apart.
  """
  @spec feed(:public | :private | :participating | :profile | :mentions, integer() | nil) ::
          {:ok, %{rows: [map()], resume: integer() | nil, more: boolean()}}
          | {:error, :offline | :timeout | :failed}
  def feed(view, resume \\ nil)
      when view in [:public, :private, :participating, :profile, :mentions] do
    span([:highwire, :timeline, :feed], %{view: view}, fn ->
      case Process.whereis(__MODULE__) do
        nil ->
          {:error, :offline}

        pid ->
          try do
            case GenServer.call(pid, {:feed, view, resume}, 15_000) do
              {:error, _reason} = error -> error
              page -> {:ok, page}
            end
          catch
            :exit, _ -> {:error, :timeout}
          end
      end
    end)
  end

  defp empty_page, do: %{rows: [], resume: nil, more: false}

  @doc """
  One message with its full thread, for the post viewer: the root
  (unboxed through `get` when it is private) and every reply in causal
  order (`patchwork.thread.sorted`, falling back to the local window).
  `focus` is the message of that thread the key named, for the viewer
  to bring into view: an edit keys its own row, so the path can arrive
  naming a message the thread holds under another key. nil when the
  message is not in the local store.

  The returned replies are threaded: each carries `:thread_depth` (the
  number of reply hops between it and root — 0 for a reply to the root,
  one per answer further down) so the post viewer can indent each reply
  under the one it answers. A reply names its parent in `branch`, the
  protocol's pointer; clients that pin `root` to the message answered
  instead of the thread's head are read the same way. `parent_key/1` is
  the one place that answers which message a reply answers, so depth and
  seating agree however deep the chain runs.

  `complete` says whether the engine's thread view answered in full. A
  read that ran out of its budget answers with the replies it had, which
  is a partial thread: the messages are real, but the chain a reply
  seats against may be missing, so a viewer should keep what it is
  already showing rather than replace it with this.

  `sent` names replies this reader published a moment ago. The engine
  acks a publish before its thread view (and this process's own feed
  window) has folded the reply in, so the page that sent one can read a
  thread without it. Those keys are fetched by key and seated like any
  other reply, so the answer shows at once instead of waiting on a view
  that has not caught up.
  """
  @spec post(binary(), [binary()]) ::
          %{root: map(), replies: [map()], focus: binary() | nil, complete: boolean()} | nil
  def post(key, sent \\ []) when is_binary(key) do
    case Process.whereis(__MODULE__) do
      nil ->
        nil

      pid ->
        # The thread is assembled here, in the caller's process. A `get`
        # per hop up the chain and the engine's thread view can take
        # seconds on a cold store, and assembling them inside the read
        # model would hold the feed's reload, every broadcast and every
        # other page behind one reader's thread.
        case post_context(pid) do
          %{} = model ->
            try do
              fetch_post(model, key, sent)
            catch
              _kind, _reason -> nil
            end

          _ ->
            nil
        end
    end
  end

  # What a thread read needs from the read model at this instant: the
  # connection, and the settled window its replies are seated from.
  defp post_context(pid) do
    GenServer.call(pid, :post_context, 5_000)
  catch
    :exit, _ -> nil
  end

  @doc """
  Publishes a public post through the local engine's `publish` RPC and
  schedules an immediate feed reload so the post lands in the timeline
  without waiting for the poll timer. Returns the new message key, or
  `{:error, reason}` when the engine is unreachable or refused.
  """
  @spec publish(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def publish(text) when is_binary(text), do: publish_content(post_content(text))

  @doc """
  Publishes a new private thread, boxed for `recipients` — the feeds a
  private message is meant to reach. Returns the new message key, or
  `{:error, reason}` when the engine is unreachable or refused.
  """
  @spec publish_private(binary(), [binary()]) :: {:ok, binary() | nil} | {:error, term()}
  def publish_private(text, recipients) when is_binary(text) do
    boxed_publish(post_content(text), recipients)
  end

  @doc """
  Stores an image in the engine's blob store and returns the SSB
  reference (`&<base64>.sha256`) a post can carry.

  The bytes travel as a muxrpc *sink* (`blobs.add`) over the same
  connection publishing uses, and the engine verifies them against that
  reference before it keeps them — so the returned ref names bytes the
  engine actually holds. The engine caps one blob at 5 MiB
  (`?BLOB_MAX_SIZE`); callers keep the upload under that.
  """
  @spec add_blob(binary()) :: {:ok, binary()} | {:error, term()}
  def add_blob(bytes) when is_binary(bytes) do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, :offline}

      pid ->
        try do
          GenServer.call(pid, {:add_blob, bytes}, 30_000)
        catch
          :exit, _ -> {:error, :offline}
        end
    end
  end

  @doc """
  Publishes a reply. `root` is the thread's root message key; `branch`
  is the parent message key (a root reply branches from the root
  itself). `channel` is the thread's channel name, when it has one: a
  reply without it reads outside the channel in other clients.
  """
  @spec reply(binary(), binary(), binary(), binary() | nil) ::
          {:ok, binary() | nil} | {:error, term()}
  def reply(root, branch, text, channel \\ nil)
      when is_binary(root) and is_binary(branch) and is_binary(text) do
    publish_content(reply_content(root, branch, text, channel))
  end

  @doc """
  Publishes a reply inside a private thread.

  The body is boxed for `recipients` and published like any other
  message, so a reply to a private post never leaves the box it arrived
  in. `recipients` are feed ids — the thread's participants plus self —
  and the box format carries seven: a larger thread is refused rather
  than trimmed, so no participant is left out of the answer. `channel`
  is the thread's channel name, when it has one.
  """
  @spec reply_private(binary(), binary(), binary(), [binary()], binary() | nil) ::
          {:ok, binary() | nil} | {:error, term()}
  def reply_private(root, branch, text, recipients, channel \\ nil)
      when is_binary(root) and is_binary(branch) and is_binary(text) do
    boxed_publish(reply_content(root, branch, text, channel), recipients)
  end

  @doc """
  Likes (`like/1`) or unlikes (`unlike/1`) a message by publishing a
  vote. The content shape matches this network's production votes
  (`{type, vote: {link, value, expression}}`), which is also what
  erlbutt's likes view consumes; a non-positive value retracts.
  """
  @spec like(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def like(key) when is_binary(key), do: publish_content(vote_content(key, 1))

  @spec unlike(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def unlike(key) when is_binary(key), do: publish_content(vote_content(key, 0))

  @doc """
  Likes or unlikes a message inside a private thread, boxing the vote for
  `recipients` so the like does not disclose the thread to the network.
  """
  @spec like_private(binary(), [binary()], 0 | 1) :: {:ok, binary() | nil} | {:error, term()}
  def like_private(key, recipients, value \\ 1) when is_binary(key) do
    boxed_publish(vote_content(key, value), recipients)
  end

  @doc """
  Follows (`follow/1`) or unfollows (`unfollow/1`) an identity by
  publishing a contact message; the engine's social graph turns it
  into a contacts-stateStream delta.
  """
  @spec follow(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def follow(id) when is_binary(id), do: publish_content(contact_content(id, true))

  @spec unfollow(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def unfollow(id) when is_binary(id), do: publish_content(contact_content(id, false))

  @doc """
  Blocks (`block/1`) or unblocks (`unblock/1`) an identity by publishing
  a contact message; the engine's social graph turns it into a
  contacts-stateStream delta.

  Blocking also retracts a follow in the same message: the block is the
  relationship the reader asked for, and a blocked feed has no business
  still being pulled into the timeline. Unblocking does not re-follow —
  the reader can decide that separately.
  """
  @spec block(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def block(id) when is_binary(id), do: publish_content(block_content(id, true))

  @spec unblock(binary()) :: {:ok, binary() | nil} | {:error, term()}
  def unblock(id) when is_binary(id), do: publish_content(block_content(id, false))

  @doc """
  Publish our word for a feed — the name, bio and picture the profile
  page edits. `fields` carries the `"name"`, `"description"` and/or
  `"image"` to send; an emptied field takes that name, bio or picture
  back, and the read falls to the feed's own word. The ack folds the
  message into the read model, so the alias applies as soon as the
  publish lands.
  """
  @spec about(binary(), map()) :: {:ok, binary() | nil} | {:error, term()}
  def about(id, fields) when is_binary(id) and is_map(fields) do
    publish_content(about_content(id, fields))
  end

  @doc """
  Announces a pub to the feeds that follow us — the `pub`-type message
  the gossip layer turns into a `conn.json` entry, so the dialer learns
  where to reach it. This is what makes an address survive past the
  one-shot invite key that first named it: the engine publishes it on
  our own feed, and its own ingest of that message is what writes the
  address into the connection book.
  """
  @spec announce_pub(binary(), integer(), binary()) :: {:ok, binary() | nil} | {:error, term()}
  def announce_pub(host, port, key)
      when is_binary(host) and is_integer(port) and is_binary(key) do
    publish_content(pub_content(host, port, key))
  end

  # -- publish content (pure; the RPC only serializes these maps) -------

  @doc false
  def post_content(text), do: %{"type" => "post", "text" => text}
  @doc false
  def reply_content(root, branch, text, channel \\ nil) do
    content = %{"type" => "post", "text" => text, "root" => root, "branch" => branch}

    if is_binary(channel) and channel != "",
      do: Map.put(content, "channel", channel),
      else: content
  end

  @doc false
  def vote_content(key, value) do
    %{"type" => "vote", "vote" => %{"link" => key, "value" => value, "expression" => "like"}}
  end

  @doc false
  def contact_content(id, following) do
    %{"type" => "contact", "contact" => id, "following" => following}
  end

  @doc false
  def block_content(id, true) do
    # One message carries both edges: the engine applies `following` and
    # `blocking` independently, so blocking is also the unfollow.
    %{"type" => "contact", "contact" => id, "following" => false, "blocking" => true}
  end

  def block_content(id, false) do
    %{"type" => "contact", "contact" => id, "blocking" => false}
  end

  @doc false
  def about_content(id, fields) when is_binary(id) and is_map(fields) do
    Map.merge(%{"type" => "about", "about" => id}, fields)
  end

  @doc false
  def pub_content(host, port, key)
      when is_binary(host) and is_integer(port) and is_binary(key) do
    # `key` arrives in the `@…=.ed25519` display form the invite code
    # and conn.json both use; the engine's gossip layer expects that same
    # shape when it folds the address into the connection book.
    %{"type" => "pub", "address" => %{"host" => host, "port" => port, "key" => key}}
  end

  @doc """
  Publish an arbitrary content map — the chokepoint for every outbound
  message (posts, replies, votes, follows, and the game messages that need a
  shape of their own). Publishing is allowed on every network: the switch
  point is Network, not a policy about who else might write the identity.

  The answer is the engine's own word on the message: a slow store answers
  late instead of failing (see `@publish_wait_ms`), and only a store that
  stays silent is reported as `{:error, :timeout}`. A refusal — offline, a
  second writer, the fork guard — comes back at once.
  """
  @spec publish_content(map()) :: {:ok, binary() | nil} | {:error, term()}
  def publish_content(content) do
    span([:highwire, :timeline, :publish], %{}, fn ->
      case Process.whereis(__MODULE__) do
        nil ->
          {:error, :offline}

        pid ->
          try do
            # This budget is the long stop (above) plus room for the
            # answer to arrive and be settled.
            GenServer.call(pid, {:publish_content, content}, @publish_wait_ms + 5_000)
          catch
            :exit, _ -> {:error, :offline}
          end
      end
    end)
  end

  @doc """
  Turns an engine refusal on a publish into words for `what`: `:post`,
  `:reply` or `:like`.

  The engine sends text, not a code: a message over its size cap, or a
  feed it holds behind the network. Any other refusal keeps the engine's
  own words, so a page never shows a sentence that says nothing.
  """
  @spec refusal_note(:post | :reply | :like, binary()) :: binary()
  def refusal_note(:like, message) when is_binary(message) do
    "That like didn't go through: " <> refusal_detail(message, :like)
  end

  def refusal_note(what, message) when is_binary(message) do
    refusal_detail(message, what)
  end

  defp refusal_detail(message, what) do
    cond do
      String.contains?(message, "must not be larger") -> too_large(what)
      String.contains?(message, "publishing is paused") -> feed_behind(what)
      true -> message
    end
  end

  defp too_large(:like), do: "the store refused it as too large."

  defp too_large(what) do
    "This #{what} is too long for the store. Shorten it and send it again. Nothing was sent."
  end

  defp feed_behind(:like) do
    "the store has not caught up with your feed, and publishing waits until it does."
  end

  defp feed_behind(_what) do
    "The store has not caught up with your feed. Publishing waits until it does. Nothing was sent."
  end

  # The two waits a reader feels. The event carries the outcome, not the
  # reason, so the dashboard's tag list stays a short list.
  defp span(event, meta, fun) do
    :telemetry.span(event, meta, fn ->
      result = fun.()
      {result, %{result: outcome(result)}}
    end)
  end

  defp outcome({:ok, _}), do: :ok
  defp outcome({:error, :offline}), do: :offline
  defp outcome({:error, :timeout}), do: :timeout
  defp outcome({:error, _}), do: :failed

  # A private message is boxed here rather than by the engine: the
  # recipient list is all a box needs, and the app already holds the
  # recipients' public keys, so the message goes out through the same
  # publish chokepoint as everything else. `recps` travels inside the
  # ciphertext — it is part of the content every recipient reads back,
  # not a field the network can see.
  defp boxed_publish(content, recipients) do
    with {:ok, box} <- private_content(content, recipients) do
      publish_content(box)
    end
  end

  @doc """
  Boxes `content` for `recipients` — a pure step with no engine or
  process involved. `recps` joins the content before it is sealed, so a
  recipient can read back who the message was for; the box format caps
  the list at seven and self must be among them, which callers who want
  to read their own message back are responsible for.
  """
  @spec private_content(map(), [binary()]) :: {:ok, binary()} | {:error, term()}
  def private_content(content, recipients) when is_map(content) do
    with {:ok, recipients} <- private_recipients(recipients) do
      plaintext = content |> Map.put("recps", recipients) |> Jason.encode!()
      {:ok, PrivateBox.encrypt(plaintext, recipients)}
    end
  end

  @doc false
  @spec private_recipients([binary()]) ::
          {:ok, [binary()]}
          | {:error, :no_recipients | {:too_many_recipients, pos_integer(), pos_integer()}}
  def private_recipients(recipients) do
    ids = recipients |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.uniq()
    limit = PrivateBox.max_recipients()

    cond do
      ids == [] ->
        {:error, :no_recipients}

      length(ids) > limit ->
        {:error, {:too_many_recipients, length(ids), limit}}

      true ->
        {:ok, ids}
    end
  end

  defp empty_payload do
    %{
      feed: [],
      messages: [],
      like_counts: %{},
      likes_by: %{},
      my_likes: [],
      index: %{},
      follows: [],
      blocked: [],
      self_id: nil,
      profiles: %{},
      blob_rev: 0,
      suggestions: [],
      contacts: []
    }
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)

    # The rail and the identity page read profiles synchronously, with
    # no process to ask, so every payload shadows into Profile's ETS
    # table first. That table belongs to the supervised Profile process,
    # not to this one, so it outlives a Timeline restart — or a test
    # case that stops the Timeline it started.
    _ = Profile.create()

    # Whom each feed follows and blocks: the contact pass leaves its
    # graph here, so a profile can answer for the feed it is about
    # rather than only for the reader. Like Profile's, these tables are
    # owned by the supervised Relations process, not by this one, so a
    # Timeline restart does not take the graph with it.
    _ = Relations.create()

    # What the last session's contact drain converged — the keys it has
    # folded, the follow edges they named, the collapsed rows the payload
    # renders. It is read off-process so the first screen can mount while
    # the file loads; the contact drain waits for it to land.
    parent = self()

    case Task.Supervisor.start_child(HighWire.TaskSupervisor, fn ->
           contacts =
             try do
               ContactCache.load()
             rescue
               _ -> ContactCache.empty()
             catch
               _, _ -> ContactCache.empty()
             end

           send(parent, {:contact_cache_loaded, contacts})
         end) do
      {:ok, _pid} -> :ok
      _ -> send(self(), {:contact_cache_loaded, ContactCache.empty()})
    end

    # The feeds the store holds an about for — the rail's filter — back
    # from the profile file, so the filter is armed at boot and the about
    # drain can resume from its cursor instead of walking the store.
    about_ids = Profile.about_ids()

    # An empty set is an about drain that never read this store, whatever
    # a cursor may say: a lost profile file would otherwise leave the rail
    # filtering against names no pass would refill.
    if MapSet.size(about_ids) == 0, do: MessageIndex.clear_cursor("about")

    state = %{
      status: :connecting,
      client: nil,
      # Publishes the engine has not answered yet (see @publish_wait_ms).
      publish_waits: %{},
      # The engine's method list and the connection it was read on.
      manifest: nil,
      manifest_client: nil,
      self_id: nil,
      contacts_ref: nil,
      contacts_primed?: false,
      contact_ref: nil,
      contact_buf: [],
      contact_fresh?: false,
      # What the store-wide contact drain is allowed to keep. A big node
      # holds hundreds of thousands of follow edits, and the first version
      # kept every one of them — here, again inside the collapse, and a
      # third time in the Suggester — so the client's memory tracked the
      # node's whole contact history rather than what the reader sees.
      # Only two things outlive a fold: the keys already folded (to skip
      # converged history when a drain re-runs) and the follow edges the
      # rail ranks against, which are one deduplicated pair per
      # relationship.
      contact_keys: MapSet.new(),
      contact_edges: MapSet.new(),
      contact_cache_ready?: false,
      # The store-wide contact drain folds into one row per author per
      # direction per spate. That fold is the single most expensive step
      # over the 200k+ edits the drain carries, and running it inside
      # every payload rebuilt it from scratch and held the Timeline — so
      # every mount queued behind it. Kept folded here instead: the rows
      # are computed when edits land (and only for the directions those
      # edits touched), and the payload merges the finished rows. The
      # spates carry their own time bounds, so a later edit merges into
      # the spate it belongs to without the messages that formed it.
      collapsed_contacts: %{by_group: %{}, rows: %{}},
      about_ref: nil,
      # True while the about tail's backlog is still arriving: a name
      # taught by the snapshot republishes once, when the sentinel closes
      # it, rather than once per item.
      about_snapshot?: true,
      # The feeds the store holds an `about` message for — the rail
      # suggests nothing else. Entries only grow, and each one is written
      # through to the profile file, so the filter is armed from disk on
      # a boot and the drain only has to fold what arrived since.
      about_ids: about_ids,
      # Tombstones and edits arrive outside the per-feed windows, so they
      # get their own live store-wide tail and land in the local index the
      # render path consults. The `*_snapshot?` flag is true while the
      # stream's backlog is still arriving: those items buffer and fold
      # together when the `{sync: true}` sentinel closes them, while every
      # item after it folds on its own as it lands.
      tombstone_ref: nil,
      tombstone_buf: [],
      tombstone_snapshot?: true,
      edit_ref: nil,
      edit_buf: [],
      edit_snapshot?: true,
      # The engine's live append push (patchwork.publicFeed.latest): a
      # tail, not a drain, so it carries no snapshot and needs no buffer.
      # A nil means one is not open yet (boot, or a drop to reconnect).
      latest_ref: nil,
      # The reopen armed by that drop, so recovery need not wait for the
      # reload heartbeat. nil means none is pending.
      latest_retry_timer: nil,
      drain_client: nil,
      # Profile pages ride a connection of their own once one is
      # opened (see pages_endpoint/1); a nil means none is open yet.
      pages_client: nil,
      last_drain_at: nil,
      follows: [],
      blocked: [],
      pending: %{},
      # Pages asked for and not yet answered — a profile's, a feed tab's:
      # the call that asked returned without a reply, and these records
      # hold where the reply goes until the rows land (see hold_page/5).
      pages: %{},
      # Refs of pages that timed out before they filled. Their stream is
      # still open — there is no cancel — so the engine keeps sending the
      # rows past the give-up; these refs mark them to drop quietly rather
      # than log one "stray" per straggler (cleared when the stream ends).
      abandoned: MapSet.new(),
      acc: [],
      # When the payload was last written for the next session; nil until
      # the first finalize of this one.
      payload_cached_at: nil,
      # key → thread head, kept across folds and restarts so a
      # conversation survives the window ageing its middle out (see
      # fold_thread_roots/2 and HighWire.ThreadGraph).
      thread_roots: ThreadGraph.load(),
      # key → the message it answers, so a reply reopened after a restart
      # keeps the indentation its missing parent would have given it (see
      # put_seat_depth/5).
      thread_parents: ThreadGraph.parents(),
      # Bodies fetched from outside the window to complete a thread whose
      # reply arrived alone (see adopt_missing/1).
      adopted: %{},
      adopt_tried: MapSet.new(),
      messages: empty_payload(),
      blob_ls_ref: nil,
      blob_timer: nil,
      blob_rev: 0,
      network: nil,
      # The last suggestion rows read from Suggester, filtered against
      # follows and blocks. Seeded from its disk cache so the rail shows
      # last session's rows immediately; Suggester keeps the cache and
      # reserve, Timeline keeps only the rows shown.
      suggestions: Suggester.get_suggestions(),
      active: %{},
      gen: 0,
      network_timer: nil,
      reload_timer: nil,
      profile_fetching?: false,
      profile_wants: MapSet.new(),
      done_count: 0,
      last_net_at: nil,
      last_gossip_at: nil,
      net_dirty: false,
      peer_meta: HighWire.PeersMeta.load(),
      # Game backfill: a store-wide backgammon drain over a dedicated SHS
      # connection. Same shape as the tombstone and edit drains, so the
      # cursor a restart resumes from is the one the pass advances.
      backgammon_ref: nil,
      backgammon_buf: [],
      backgammon_snapshot?: true,
      backgammon_client: nil,
      # Chess has the same shape: one walk of the store per boot, then a
      # live tail on its own connection.
      chess_ref: nil,
      chess_buf: [],
      chess_snapshot?: true,
      chess_client: nil
    }

    if Sidecar.enabled?() do
      # A new session opens on the feed the last one closed: with the
      # cached first screen in hand the first mount draws rows, names
      # and avatars while the engine connects, and the window's first
      # payload replaces them wholesale. The saved rail draw is seeded
      # so the first candidate list matches it and the contacts hold,
      # and the suggestion cache shows the last known rows meanwhile.
      send(self(), :connect)
      {:ok, seed_cached_screen(state)}
    else
      {:ok, %{state | status: :disabled}}
    end
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    {:reply, {state.status, state.messages}, state}
  end

  def handle_call(:shuffle_contacts, _from, state) do
    contacts = Contacts.redraw()
    payload = Map.put(state.messages, :contacts, contacts)

    # Save only a screen with an identity; an empty boot screen waits for
    # the first full payload.
    if is_binary(Map.get(payload, :self_id)), do: TimelineCache.save(payload)
    if state.status == :ok, do: broadcast_updated(payload)

    {:reply, contacts, %{state | messages: payload}}
  end

  def handle_call(:diagnose, _from, state) do
    {:reply, run_probes(state), state}
  end

  def handle_call(:transfer_status, _from, state) do
    {:reply, transfer_status(state, System.monotonic_time(:millisecond)), state}
  end

  def handle_call(:network, _from, state) do
    {:reply, Map.get(state, :network), state}
  end

  def handle_call(:peer_meta, _from, state) do
    {:reply, Map.get(state, :peer_meta, %{}), state}
  end

  def handle_call(:viewer, _from, state) do
    {:reply,
     %{
       status: state.status,
       self_id: state.self_id,
       follows: state.follows,
       blocked: blocked_ids(state),
       blob_rev: state.blob_rev
     }, state}
  end

  # The page is asked for here and answered from the stream: the call
  # returns without a reply while the rows are on their way, so a
  # connection busy with the heartbeat's reload delays this page without
  # ever failing it, and without holding the GenServer for the wait.
  def handle_call({:profile_feed, id, resume}, from, state) do
    {client, state} = pages_endpoint(state)

    case fetch_profile(client, id, resume) do
      {:pending, ref} ->
        Logger.debug("timeline: profile roots page waiting for its rows ref=#{inspect(ref)}")
        {:noreply, hold_page(state, ref, from, client, profile_page_spec())}

      reply ->
        {:reply, reply, state}
    end
  end

  # A feed tab's page rides the same held-page path as a profile page,
  # for the same reason: its rows are ordered frames behind every stream
  # the heartbeat's reload opens, and waiting for them inline is what the
  # two-second drain window kept giving up on.
  def handle_call({:feed, view, resume}, from, state) do
    {client, state} = pages_endpoint(state)

    case fetch_view(state, client, view, resume) do
      {:pending, ref, spec} ->
        Logger.debug("timeline: #{spec.what} page waiting for its rows ref=#{inspect(ref)}")
        {:noreply, hold_page(state, ref, from, client, spec)}

      reply ->
        {:reply, reply, state}
    end
  end

  def handle_call(:post_context, _from, state) do
    {:reply, post_model(state), state}
  end

  def handle_call({:post, key}, _from, state) do
    {:reply, fetch_post(post_model(state), key), state}
  end

  def handle_call({:post, key, sent}, _from, state) do
    {:reply, fetch_post(post_model(state), key, sent), state}
  end

  def handle_call({:add_blob, bytes}, _from, state) do
    {:reply, store_blob(state, bytes), state}
  end

  # Every outbound message passes here, so the one check that keeps a
  # second writer from forking the feed sits here too: a store another
  # client is still appending to refuses the publish before the engine
  # signs anything.
  def handle_call({:publish_content, content}, from, state) do
    case SecondWriter.check() do
      :ok -> publish_to_engine(state, content, from)
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp publish_to_engine(state, content, from) do
    with true <- is_pid(state.client),
         true <- Process.alive?(state.client) do
      tag = Client.ask(state.client, ["publish"], [content])
      {:noreply, watch_publish(state, tag, content, from)}
    else
      _ -> {:reply, {:error, :offline}, state}
    end
  catch
    kind, reason -> {:reply, {:error, {kind, reason}}, state}
  end

  # A publish the engine has not answered yet: the message waits here with
  # the caller to answer, until the engine's word arrives (handle_info) or
  # the long stop runs out.
  defp watch_publish(state, tag, content, from) do
    timer = Process.send_after(self(), {:publish_overdue, tag}, @publish_wait_ms)
    %{state | publish_waits: Map.put(state.publish_waits, tag, {content, from, timer})}
  end

  defp settle_publish(state, content, {:ok, %{"key" => key}}) when is_binary(key) do
    {{:ok, key}, state |> inject_published(key, content) |> reload_soon()}
  end

  defp settle_publish(state, _content, {:ok, _other}), do: {{:ok, nil}, reload_soon(state)}

  defp settle_publish(state, _content, {:error, reason}), do: {{:error, reason}, state}

  # A blob is no use to anyone until the engine holds it, and the engine
  # advertises what it holds: the push tells peers that ask for it that we
  # have it (erlbutt answers it outright, and falls back to wanting the
  # blob if the store somehow lost it). Its own answer decides nothing, so
  # the add's success is what this reports.
  defp store_blob(state, bytes) do
    with true <- is_pid(state.client),
         true <- Process.alive?(state.client) do
      ref = Blob.ref(bytes)

      case Client.sink(state.client, ["blobs", "add"], [ref], bytes) do
        {:ok, _true} ->
          _ = Client.call(state.client, ["blobs", "push"], [ref], 5_000)
          {:ok, ref}

        {:error, reason} ->
          {:error, reason}
      end
    else
      _ -> {:error, :offline}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # The publish ack beats any reload: fold the message into the window
  # and rebroadcast now, so a like's heart fills on the publish
  # round-trip instead of waiting out a window re-stream — and so a
  # reload whose streams opened before the publish landed cannot
  # finalize without it. The reload that follows rebuilds from the
  # store and agrees.
  defp inject_published(%{self_id: id} = state, key, content) when is_binary(id) do
    envelope = %{
      "key" => key,
      "value" => %{
        "author" => id,
        "timestamp" => System.system_time(:millisecond),
        "content" => content
      }
    }

    # An about is our word for its target the moment it publishes: fold
    # it into the read model here, before the finalize broadcasts, so
    # this ack's payload carries the new name and the pages read it
    # without waiting out the drain's live tail. The tail delivers the
    # same message later; the second fold writes the same slot.
    {state, _wrote?} = fold_about(%{state | acc: [envelope | state.acc]}, envelope)

    # A follow is our word the moment it publishes too. Contact rows
    # read the store-wide drain's collapse and drop the window's own
    # contact messages, so without this fold the row would wait out the
    # drain's next pass — up to @drain_refresh_ms, and only while a tab
    # is open to heartbeat it. Its key joins contact_keys so the drain's
    # later delivery of the same message is filtered as known.
    state =
      if contact?(envelope) do
        before_edges = state.contact_edges

        state = %{
          state
          | contact_keys: MapSet.put(state.contact_keys, envelope["key"]),
            contact_edges: fold_edges(state.contact_edges, [envelope]),
            collapsed_contacts: fold_contacts(state.collapsed_contacts, [envelope])
        }

        # The drain may never fold this one: its key is already known, so
        # the later delivery is filtered as a repeat. The graph and the
        # disk learn it here instead, or a follow the reader just made
        # would read back at them as unknown until the store was walked
        # again.
        Relations.fold(envelope)
        ContactCache.put_keys([envelope["key"]])

        ContactCache.put_edges(
          MapSet.to_list(MapSet.difference(state.contact_edges, before_edges))
        )

        ContactCache.put_groups(touched_groups([envelope], state.collapsed_contacts))

        # The relationship itself, beside its row: follows and blocked
        # are what the payload carries and what the next reload opens
        # feeds from. Left to the engine's own delta, the press and the
        # payload disagree for as long as that delta takes — the button
        # the reader just pressed reads the old state back at them — and
        # the window waits on the same delta for the feed it was handed
        # a moment ago.
        was = {state.follows, blocked_ids(state)}
        state = fold_relationship(state, content)

        if {state.follows, blocked_ids(state)} == was do
          state
        else
          # A moved list answers the rail too: the feed just followed is
          # still sitting in "Whom to follow" in front of the reader.
          # The rows this list now covers leave at once, and the short
          # sync starts so a replacement is drawn behind them rather
          # than up to the 11s poll away.
          state
          |> drop_covered_suggestions()
          |> schedule_suggestions_sync(@suggestions_sync_tries)
        end
      else
        state
      end

    finalize(state)
  end

  defp inject_published(state, _key, _content), do: state

  # One edge of the graph, the way the press that wrote it meant it. The
  # engine's stateStream says the same thing later and folds nothing
  # twice; this is the read model agreeing with itself in between.
  defp fold_relationship(state, %{"contact" => id} = content) when is_binary(id) do
    case contact_action(content) do
      :followed ->
        %{state | follows: Enum.uniq([id | state.follows])}

      :unfollowed ->
        %{state | follows: List.delete(state.follows, id)}

      # A block arrives with the follow's retraction already in it.
      :blocked ->
        %{
          state
          | follows: List.delete(state.follows, id),
            blocked: Enum.uniq([id | blocked_ids(state)])
        }

      :unblocked ->
        %{state | blocked: List.delete(blocked_ids(state), id)}
    end
  end

  defp fold_relationship(state, _content), do: state

  # The rows this list now covers leave the rail: they are answered
  # already, and the reader is looking at the ones they just answered.
  # The stored rows are what the next compare reads, so pruning them
  # here is what keeps a stale row from coming back as "fresh" a poll
  # later.
  defp drop_covered_suggestions(state) do
    stored = Map.get(state, :suggestions, [])
    fresh = reject_covered(stored, state.follows, blocked_ids(state))

    if fresh == stored, do: state, else: %{state | suggestions: fresh}
  end

  @impl true
  def handle_cast({:set_activity, pid, true}, state) do
    {:noreply, put_active(state, pid)}
  end

  def handle_cast({:set_activity, pid, false}, state) do
    {:noreply, drop_active(state, pid)}
  end

  def handle_cast(:refresh_suggestions, state) do
    Suggester.refresh()
    {:noreply, schedule_suggestions_sync(state, @suggestions_sync_tries)}
  end

  def handle_cast({:ensure_profiles, ids}, state) do
    known = state |> Map.get(:messages, %{}) |> Map.get(:profiles, %{})

    wants =
      ids
      |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "@")))
      |> Enum.reject(&Map.has_key?(known, &1))
      |> MapSet.new()
      |> MapSet.union(Map.get(state, :profile_wants, MapSet.new()))

    state = Map.put(state, :profile_wants, wants)
    {:noreply, kick_wanted_profiles(state)}
  end

  def handle_cast({:want_blobs, refs}, state) do
    # Every ref a page asks for is one someone is about to look at, local
    # or not; the access log keeps that question for pruning decisions.
    refs = refs |> Enum.filter(&is_binary/1) |> Enum.uniq()
    BlobAccess.touch_refs(refs)

    missing = Enum.reject(refs, &Blob.local?/1)

    if missing != [] and is_pid(state.client) and Process.alive?(state.client) do
      client = state.client
      spawn(fn -> want_missing_blobs(client, missing) end)
    end

    {:noreply, state}
  end

  defp put_active(state, pid) do
    if Map.has_key?(state.active, pid) do
      state
    else
      ref = Process.monitor(pid)
      state = %{state | active: Map.put(state.active, pid, ref)}
      if map_size(state.active) == 1, do: activate(state), else: state
    end
  end

  defp drop_active(state, pid) do
    case Map.pop(state.active, pid) do
      {nil, _} ->
        state

      {ref, active} ->
        Process.demonitor(ref, [:flush])
        state = %{state | active: active}
        if map_size(active) == 0, do: deactivate(state), else: state
    end
  end

  defp activate(state) do
    state
    |> schedule_network(0)
    |> schedule_reload(0)
  end

  defp deactivate(state) do
    state = cancel_timer(state, :network_timer)
    state = cancel_timer(state, :reload_timer)
    state = cancel_timer(state, :latest_retry_timer)
    %{state | gen: state.gen + 1}
  end

  defp cancel_timer(state, key) do
    case Map.get(state, key) do
      nil ->
        state

      ref ->
        Process.cancel_timer(ref)
        Map.put(state, key, nil)
    end
  end

  defp schedule_network(state, delay) do
    if state.network_timer == nil and active?(state) do
      %{state | network_timer: Process.send_after(self(), {:network, state.gen}, delay)}
    else
      state
    end
  end

  # The sync is a sampling loop, not a one-shot: it re-arms itself
  # while the fresh rows have not landed and it still has window left.
  defp schedule_suggestions_sync(state, tries) do
    if active?(state) do
      Process.send_after(self(), {:suggestions_sync, tries}, @suggestions_sync_ms)
    end

    state
  end

  defp schedule_reload(state, delay) do
    if state.reload_timer == nil and active?(state) do
      %{state | reload_timer: Process.send_after(self(), {:reload, state.gen}, delay)}
    else
      state
    end
  end

  # Arm the append tail's reopen after a drop. One at a time — a tail
  # already being retried needs no second timer — and open_latest/1
  # cancels this on success, so a reload that reopened the tail first
  # does not leave a timer armed that would then block the next drop's.
  defp schedule_latest_retry(state, attempt) do
    if Map.get(state, :latest_retry_timer) == nil and active?(state) do
      timer =
        Process.send_after(
          self(),
          {:reopen_latest, state.gen, attempt},
          latest_retry_delay(attempt)
        )

      Map.put(state, :latest_retry_timer, timer)
    else
      state
    end
  end

  defp latest_retry_delay(attempt) do
    # Cap the exponent before raising: attempt counts consecutive
    # failures with no bound, and 2^large would build a bignum only for
    # min/2 to take it straight back down.
    (@latest_retry_ms * Integer.pow(2, min(attempt - 1, 16)))
    |> min(@latest_retry_max_ms)
  end

  # The boot paths open windows directly, not through a reload request.
  # Arm the heartbeat from there too, without schedule_reload/2's
  # active?/1 gate — that set is about live connections, and boot has
  # none yet; a stalled boot still needs a timer to retry on.
  defp ensure_heartbeat(state) do
    if state.reload_timer == nil do
      %{state | reload_timer: Process.send_after(self(), {:reload, state.gen}, @reload_ms)}
    else
      state
    end
  end

  # A fresh publish (or any reason to refresh right now): drop the queued
  # poll and re-open the feeds on the next tick instead of waiting.
  defp reload_soon(state) do
    state = cancel_timer(state, :reload_timer)
    send(self(), {:reload, state.gen})
    state
  end

  defp active?(state), do: map_size(state.active) > 0

  # The engine's method list, read once for this connection. The client
  # pid rides in the record: a reconnect is a new engine process, whose
  # manifest is read again rather than inherited from the old one. A read
  # that fails is not kept, so the next poll tries again.
  defp ensure_manifest(%{client: client} = state) when is_pid(client) do
    if Map.get(state, :manifest_client) == client do
      state
    else
      case fetch_manifest(client) do
        nil -> state
        manifest -> state |> Map.put(:manifest_client, client) |> Map.put(:manifest, manifest)
      end
    end
  end

  defp ensure_manifest(state), do: state

  # gossip.peers is the whole report in one call, when the engine has it.
  # Build the report from the manifest the engine publishes: read once per
  # connection, and each call asks only for a method the manifest lists.
  # `manifest` is nil on first use (read here), :unknown when the engine
  # would not answer one. Public (with @doc false) so tests can drive the
  # assembly without a live engine.
  @doc false
  def fetch_network(client, peer_meta \\ %{}, manifest \\ nil) do
    if is_pid(client) and Process.alive?(client) do
      manifest = manifest || fetch_manifest(client) || :unknown

      case gossip_report(client, manifest) do
        nil ->
          merge_cache_into_report(fallback_report(client, peer_meta, manifest), peer_meta)

        net ->
          net = Map.put(net, "knownPeers", fetch_known_peers(client, manifest))
          peer_meta = update_dial_outcomes(peer_meta, net)
          merge_cache_into_report(net, peer_meta)
      end
    else
      HighWire.PeersMeta.seed_report(peer_meta)
    end
  catch
    kind, reason ->
      log_network_failure("fetch", kind, reason, __STACKTRACE__)
      HighWire.PeersMeta.seed_report(peer_meta)
  end

  # The method list the engine serves, nested by namespace. An engine
  # that will not answer one is not the same as a broken engine: the
  # calls go out as they always have and the engine's own answer decides.
  defp fetch_manifest(client) do
    case Client.call(client, ["manifest"], [], 10_000) do
      {:ok, %{} = manifest} -> manifest
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp gossip_report(client, manifest) do
    case call_listed(client, manifest, ["gossip", "peers"]) do
      {:ok, net} when is_map(net) -> net
      _ -> nil
    end
  end

  # An engine without gossip.peers: build the same dashboard out of
  # whatever else its manifest lists — on erlbutt, the admin namespace.
  #
  # "partial" says the engine still owes something: it lists gossip.peers
  # and did not answer, or it serves no manifest. An engine whose manifest
  # leaves gossip.peers out gives the whole report. Neither RPC answering
  # leaves a cache-seeded report rather than nil: the engine being down is
  # not the same as having no peers. "seeded" marks it.
  defp fallback_report(client, peer_meta, manifest) do
    {enabled, dialer_answered} =
      case call_listed(client, manifest, ["admin", "dialer", "status"]) do
        {:ok, %{"enabled" => value}} when is_boolean(value) -> {value, true}
        {:ok, _other} -> {nil, true}
        _ -> {nil, false}
      end

    {connections, connected_answered} = connected_ids(client, manifest)
    known = fetch_known_peers(client, manifest)

    if dialer_answered or connected_answered do
      report = %{
        "connections" => connections,
        "knownPeers" => known,
        "dialTry" => []
      }

      report = if partial_report?(manifest), do: Map.put(report, "partial", true), else: report
      if is_nil(enabled), do: report, else: Map.put(report, "enabled", enabled)
    else
      HighWire.PeersMeta.seed_report(peer_meta)
    end
  catch
    _, _ -> HighWire.PeersMeta.seed_report(peer_meta)
  end

  defp partial_report?(manifest) when is_map(manifest),
    do: manifest_method?(manifest, ["gossip", "peers"])

  defp partial_report?(_manifest), do: true

  # admin.peers.connected answers one-entry [{id}] rows; unwrapped to
  # the plain id list gossip.peers hands out.
  defp connected_ids(client, manifest) do
    case call_listed(client, manifest, ["admin", "peers", "connected"]) do
      {:ok, rows} when is_list(rows) ->
        ids =
          Enum.flat_map(rows, fn
            %{"id" => id} when is_binary(id) -> [id]
            _ -> []
          end)

        {ids, true}

      _ ->
        {[], false}
    end
  catch
    _, _ -> {[], false}
  end

  # admin.peers.known — the conn.json address book — rides the same
  # 10s network refresh so the /network dashboard renders it with the
  # live report. Engines predating the admin namespace answer a method
  # error; the book simply stays empty.
  defp fetch_known_peers(client, manifest) do
    case call_listed(client, manifest, ["admin", "peers", "known"]) do
      {:ok, peers} when is_list(peers) -> Enum.filter(peers, &is_map/1)
      _ -> []
    end
  catch
    _, _ -> []
  end

  # Ask for a method only when the engine's manifest lists it. Without a
  # manifest (:unknown) there is nothing to go on, so the call goes out
  # as it always has and the engine's own answer decides.
  defp call_listed(client, :unknown, name), do: Client.call(client, name, [], 2_000)

  defp call_listed(client, manifest, name) do
    if manifest_method?(manifest, name) do
      Client.call(client, name, [], 2_000)
    else
      :skip
    end
  end

  # The manifest nests namespaces and names each method's kind at the
  # leaf: %{"whoami" => "async", "admin" => %{"peers" => %{"known" => "async"}}}.
  defp manifest_method?(manifest, [name]) when is_map(manifest),
    do: is_binary(Map.get(manifest, name))

  defp manifest_method?(manifest, [name | rest]) when is_map(manifest) do
    case Map.get(manifest, name) do
      %{} = nested -> manifest_method?(nested, rest)
      _ -> false
    end
  end

  defp manifest_method?(_manifest, _name), do: false

  # When the engine is live, fold cached peer hints (from other sessions)
  # into the report so recent activity elsewhere still helps understand
  # connectivity. Only address-keyed cache entries can be meaningfully
  # placed; deduplicate by address/id, preferring engine data. The engine's
  # book is the list of addresses it still knows; the cache adds only the
  # ones we have actually reached, so an address the engine dropped (or
  # that only ever announced itself) does not linger on the page. The
  # cache-seeded report uses the same rule (PeersMeta.reached?/1), so an
  # engine that goes down drops back to the peers the page was showing.
  #
  # The cache is a hint, so a failed merge keeps the engine's report. A
  # report that comes with a `peer_meta` of its own keeps it: the
  # cache-seeded report names only the peers we reached, and the view
  # draws from that map.
  defp merge_cache_into_report(%{"knownPeers" => known} = report, peer_meta)
       when is_list(known) and is_map(peer_meta) do
    known_list = Enum.filter(known, &is_map/1)

    present =
      known_list
      |> Enum.flat_map(fn
        %{"address" => addr} when is_binary(addr) -> [addr]
        %{"id" => id} when is_binary(id) -> [id]
        _ -> []
      end)
      |> MapSet.new()

    cached =
      peer_meta
      |> Enum.filter(fn {k, v} ->
        is_binary(k) and is_map(v) and String.starts_with?(k, "net:")
      end)
      |> Enum.reduce([], fn {addr, v}, acc -> merge_cached_entry(acc, present, addr, v) end)
      |> Enum.reverse()

    merged = known_list ++ cached

    report
    |> Map.put("knownPeers", sort_known_peers(merged, report["connections"] || []))
    |> Map.put_new("peer_meta", peer_meta)
  catch
    kind, reason ->
      log_network_failure("cache merge", kind, reason, __STACKTRACE__)
      Map.put_new(report, "peer_meta", peer_meta)
  end

  defp merge_cache_into_report(%{} = report, peer_meta) do
    Map.put_new(report, "peer_meta", peer_meta)
  end

  defp merge_cache_into_report(report, _peer_meta), do: report

  # A failed assembly leaves a cache-seeded report in place, which reads
  # to the view as "the local service is not answering". Name the cause.
  defp log_network_failure(where, kind, reason, stacktrace) do
    Logger.warning("timeline: network #{where} failed: #{inspect({kind, reason})}")
    Logger.debug("timeline: network #{where} stacktrace: #{inspect(stacktrace, limit: 8)}")
  end

  # A cache entry joins the list only when the engine's own book does
  # not already carry that address, and only when the cache saw a session
  # there. An announcement on its own is not history the page should show.
  defp merge_cached_entry(acc, present, addr, v) do
    if MapSet.member?(present, addr) or not HighWire.PeersMeta.reached?(v) do
      acc
    else
      [build_cache_peer(addr, v) | acc]
    end
  end

  # One-shot history pull: open the stream and hand back the ref — the
  # rows are read in handle_info/3 as they land, never drained here (see
  # @page_wait_ms for why). `order: "timestamp"` is the profile page's
  # chronological view — without it the engine pages by thread activity,
  # so a bumped thread jumps above more recent posts.
  #
  # A stream that would not open is a failed page, not an empty one: the
  # reader is owed a refusal they can recognize and ask against, never
  # history that quietly looks spent.
  defp fetch_profile(client, id, resume) do
    props = %{"id" => id, "limit" => @profile_page, "reverse" => true, "order" => "timestamp"}
    props = if is_integer(resume), do: Map.put(props, "resume", resume), else: props

    if is_pid(client) and Process.alive?(client) do
      case Client.stream(
             client,
             ["patchwork", "profile", "roots"],
             [props],
             self()
           ) do
        {:ok, ref} -> {:pending, ref}
        other -> page_error("profile roots", {:stream, other})
      end
    else
      {:error, :offline}
    end
  catch
    kind, reason -> page_raised("profile roots", kind, reason)
  end

  # The caller's answer is owed from here on: its rows are still on the
  # wire, so the call has returned without a reply and this record holds
  # where that reply goes. The timer is the backstop for rows that never
  # come — without it a silent stream would leave the caller waiting the
  # full length of its own call. The connection is remembered with it: a
  # page's rows ride the connection that opened them, so only that
  # connection going away can call the page lost.
  defp hold_page(state, ref, from, client, spec) do
    page =
      Map.merge(spec, %{
        from: from,
        client: client,
        acc: [],
        at: System.monotonic_time(:millisecond),
        timer: Process.send_after(self(), {:page_timeout, ref}, @page_wait_ms)
      })

    Map.put(state, :pages, Map.put(Map.get(state, :pages, %{}), ref, page))
  end

  # One page, one answer: the reply goes to whoever asked, the ref stops
  # being watched, and the backstop timer is taken back with it, so a page
  # that has already answered is never asked about again.
  defp answer_page(state, ref, reply) do
    case Map.fetch(state.pages, ref) do
      {:ok, page} ->
        _ = Process.cancel_timer(page.timer)

        if is_map(reply) do
          Logger.debug(
            "timeline: #{page.what} rows landed #{System.monotonic_time(:millisecond) - page.at}ms after the ask"
          )
        end

        GenServer.reply(page.from, reply)
        %{state | pages: Map.delete(state.pages, ref)}

      :error ->
        state
    end
  end

  # Pages ride the connection that opened them: with that connection gone
  # their rows are not coming, so the callers waiting on them are refused
  # now rather than left to run into their own give-up. A page on another
  # connection is untouched — its rows are still on their way.
  defp fail_pages(state, client, reason) do
    state
    |> Map.get(:pages, %{})
    |> Enum.filter(fn {_ref, page} -> Map.get(page, :client) == client end)
    |> Enum.reduce(state, fn {ref, _page}, acc -> answer_page(acc, ref, {:error, reason}) end)
  end

  # The page the rows make: markers split off for the cursor, the surplus
  # row an extra read may catch trimmed so the page stays the width it
  # asked for, and the rows sorted into the order they are read in. How
  # the stream ended is decided before the frames get here — the rows
  # alone cannot tell a quiet end from a cut one, and reporting the second
  # as the first is what makes a failed load read as the end of the feed.
  defp profile_page_spec do
    %{what: "profile roots", limit: @profile_page, build: &profile_page_frames/2, model: nil}
  end

  defp profile_page_frames(frames, _model) do
    {markers, rows} = Enum.split_with(frames, &(&1["marker"] == true))
    rows = Enum.take(rows, @profile_page)
    cursor = private_cursor(markers)

    %{
      # Sorted here, not just requested: an engine that does not
      # understand `order: "timestamp"` pages by thread activity, which
      # interleaves a bumped thread above more recent posts. Every row
      # carries the root timestamp either way, so the visible order is
      # fixed regardless of what the engine did. The set is still the
      # engine's window — this cannot recover a post that window
      # dropped — but the two nearly coincide outside feeds where old
      # threads stay busy.
      rows:
        rows
        |> Enum.map(&Map.drop(&1, ["latestReplies", "bumps"]))
        |> Enum.sort_by(& &1["timestamp"], :desc),
      resume: cursor,
      more: is_integer(cursor)
    }
  end

  # -- paged feed tabs -----------------------------------------------------

  # The engine view behind each tab. Every tab is a thread-root scope in
  # the engine (publicFeed, participatingFeed, mentionsFeed, profile,
  # privateFeed) paged by the same resume marker, so the UI never runs
  # out of feed; `profile` targets this account's own roots.
  defp fetch_view(state, client, :public, resume),
    do: fetch_roots(state, client, "publicFeed", %{}, resume, false)

  defp fetch_view(state, client, :participating, resume),
    do: fetch_roots(state, client, "participatingFeed", %{}, resume, false)

  defp fetch_view(state, client, :mentions, resume),
    do: fetch_roots(state, client, "mentionsFeed", %{}, resume, false)

  defp fetch_view(state, client, :private, resume),
    do: fetch_roots(state, client, "privateFeed", %{}, resume, true)

  defp fetch_view(%{self_id: id} = state, client, :profile, resume) when is_binary(id),
    do: fetch_roots(state, client, "profile", %{"id" => id}, resume, false)

  defp fetch_view(_state, _client, :profile, _resume), do: empty_page()

  # One patchwork.<Feed>.roots page: the stream is opened here and the
  # caller's answer is held until its rows land (see @page_wait_ms). The
  # trailing {marker, resume} frame (only sent on a full page) carries
  # the integer cursor for the next one. Rows are shaped like feed rows;
  # private items arrive freshly decrypted from the view.
  #
  # Every way this can fail returns an error, never an empty page: an
  # empty last page is a statement about history, and dressing a dead
  # client or a refused stream in one is what reads a failed load as the
  # end of the feed. The log keeps the reason the caller has no room for.
  defp fetch_roots(state, client, feed, extra, resume, private?) do
    props = Map.merge(%{"limit" => @roots_page, "reverse" => true}, extra)
    props = if is_integer(resume), do: Map.put(props, "resume", resume), else: props
    what = "#{feed} roots"

    try do
      if is_pid(client) and Process.alive?(client) do
        case Client.stream(client, ["patchwork", feed, "roots"], [props], self()) do
          {:ok, ref} ->
            model = %{
              self_id: state.self_id,
              private?: private?,
              mentioned?: feed == "mentionsFeed",
              like_counts: page_like_counts(state),
              counts: window_reply_counts(state)
            }

            {:pending, ref,
             %{what: what, limit: @roots_page, build: &roots_page_frames/2, model: model}}

          other ->
            page_error(what, {:stream, other})
        end
      else
        {:error, :offline}
      end
    catch
      kind, reason -> page_raised(what, kind, reason)
    end
  end

  # The page the frames make: `:done` was the engine spending the
  # history, a full page is a marker for the next one. The rows come off
  # the ask's own counts, so a page is drawn the way the window stood
  # when it was asked for, not however the window moved while it rode
  # the connection.
  defp roots_page_frames(frames, model) do
    {markers, items} = Enum.split_with(frames, &(&1["marker"] == true))
    items = Enum.take(items, @roots_page)
    cursor = private_cursor(markers)

    rows =
      Enum.map(items, fn item ->
        row =
          root_row(
            item,
            model.self_id,
            model.private?,
            Map.get(model.counts, item["key"]),
            model.mentioned?
          )

        Map.put(row, :likes, Map.get(model.like_counts, item["key"], row.likes))
      end)

    %{rows: rows, resume: cursor, more: is_integer(cursor)}
  end

  defp page_like_counts(%{messages: %{like_counts: counts}}) when is_map(counts), do: counts
  defp page_like_counts(_state), do: %{}

  defp page_error(what, {:stream, reason}) do
    Logger.warning("timeline: #{what} stream failed: #{inspect(reason)}")
    {:error, :failed}
  end

  defp page_error(what, :timeout) do
    Logger.warning("timeline: #{what} page timed out")
    {:error, :timeout}
  end

  defp page_raised(what, kind, reason) do
    Logger.warning("timeline: #{what} page raised: #{inspect({kind, reason})}")
    {:error, :failed}
  end

  defp private_cursor(markers) do
    case List.last(markers) do
      %{"resume" => r} when is_integer(r) -> r
      _ -> nil
    end
  end

  # The page's rows are in, and either its marker has landed or one row
  # past the page has — the marker follows the last row, so that extra
  # row is what puts the cursor in hand. Once one of those holds the page
  # is full, however much more the stream is offering.
  defp page_full?(acc, page) do
    rows = Enum.count(acc, &(&1["marker"] != true))

    rows > page or (rows == page and Enum.any?(acc, &(&1["marker"] == true)))
  end

  # -- post viewer ---------------------------------------------------------

  # The slice of the read model a thread is assembled from, off the
  # GenServer's own state so the reads can run beside it.
  defp post_model(state) do
    %{
      client: Map.get(state, :client),
      acc: Map.get(state, :acc, []),
      pending: Map.get(state, :pending, %{}),
      messages: Map.get(state, :messages, empty_payload()),
      # The conversation graph, for a window that no longer holds the
      # chain a nested reply answers (see seat_thread/5).
      thread_roots: thread_roots(state),
      thread_parents: thread_parents(state)
    }
  end

  # The viewer's data: the root (read from the window when it holds it
  # unboxed, and from the engine's unboxing `get` otherwise — the window
  # only holds the boxed form of private messages) plus every reply. A
  # URL may point at a reply whose root is elsewhere; one level of
  # `content.root` resolution lands on the thread root.
  defp fetch_post(state, key, sent \\ []) do
    window = post_window(state)

    case fetch_msg(state, window, key) do
      nil ->
        nil

      named ->
        {root, resolved?} = resolve_root(state, window, key, named)
        {replies, complete?} = thread_replies(state.client, window, root["key"])

        # The view's own replies join what this read already holds, so the
        # sent-key pass neither fetches nor re-adds a reply the thread
        # carries — a reload reads a thread the view names, and a `get`
        # per key would be a round trip for a message already in hand.
        held = [named, root] ++ replies
        known = held ++ sent_messages(state, window, root["key"], held, sent)
        replies = post_replies(state, window, root["key"], known, replies)

        %{
          root: root,
          replies: replies,
          focus: thread_focus(root, replies, named),
          # A root the walk could not reach is the best answer this read
          # has, not a statement about the thread: a viewer with a thread
          # already drawn keeps it rather than rebase on a shorter walk.
          complete: complete? and resolved?
        }
    end
  end

  # The page reads the raw per-feed window, which the payload's
  # take(2000) never truncated — a deep thread whose older replies fell
  # outside the payload copy still seats them from here. Only a SETTLED
  # acc counts: open_windows resets acc to [] and refills it across the
  # whole stream — on every heartbeat reload — so a mid-reload acc is a
  # partial window, and replies computed from it come out missing
  # parents and forks alike. Until finalize lands, the last payload's
  # window is the freshest complete copy there is.
  defp post_window(state) do
    settled? = map_size(Map.get(state, :pending, %{})) == 0

    case Map.get(state, :acc, []) do
      acc when settled? and acc != [] -> acc
      _ -> Map.get(state.messages, :messages, [])
    end
  end

  # Walk up from the message the path names to the thread's first
  # message. `named` is that message, already fetched under `key`, so
  # the walk starts without a second lookup.
  defp resolve_root(state, window, key, named) do
    resolve_thread_root(state, window, key, named, MapSet.new([key]), @thread_root_depth)
  end

  # Which message of the thread the path named, for the viewer to bring
  # into view. The path can carry a message with no place in the thread
  # as it stands — an edit keys its own row — so an edit is followed to
  # the post it revises. The root names nothing: the page opens on it
  # anyway, and so does a message nothing here holds.
  defp thread_focus(root, replies, named) do
    target = target_key(named)

    if is_binary(target) and target != root["key"] and
         Enum.any?(replies, &(&1["key"] == target)) do
      target
    end
  end

  # An edit carries the message it revises under revisionRoot, and that
  # is the message on the page — the edit itself never renders there.
  defp target_key(%{"value" => %{"content" => %{"type" => "post-edit"} = content}} = msg) do
    case content do
      %{"revisionRoot" => id} when is_binary(id) -> id
      _ -> msg["key"]
    end
  end

  defp target_key(%{"key" => key}) when is_binary(key), do: key

  defp target_key(_msg), do: nil

  # Walk up to the thread's first message: most clients name that message
  # in root, while others point root at the parent reply (or at branch),
  # so one hop can land in the middle of the thread. The seen set keeps a
  # malformed cycle from walking forever, and the depth budget keeps an
  # acyclic chain from doing it either — each step can be a remote `get`,
  # so an unbounded chain is an unbounded fan-out of remote calls on
  # every open.
  # Answers `{root, resolved?}`. `resolved?` is false only when the walk
  # stopped because a parent could not be read — not when it reached a
  # message that names no parent, which is what a real thread head does.
  # The two cases are otherwise the same answer, and a reader sees the
  # difference: a walk cut short draws the message the path named as its
  # own thread, which is the wrong thread root by every other read.
  defp resolve_thread_root(state, window, key, msg, seen, depth) do
    parent = parent_key(msg)

    if depth > 0 and is_binary(parent) and parent != key and not MapSet.member?(seen, parent) do
      case fetch_msg(state, window, parent) do
        nil ->
          {msg, false}

        up ->
          resolve_thread_root(state, window, parent, up, MapSet.put(seen, parent), depth - 1)
      end
    else
      {msg, true}
    end
  end

  # The window first: a message it already holds unboxed is the message,
  # and a remote `get` for it is a round trip for nothing. Only a message
  # the window lacks — or holds boxed, as a private one arrives — needs
  # the engine's unboxing `get`.
  defp fetch_msg(state, window, key) do
    case Enum.find(window, &(&1["key"] == key)) do
      %{"value" => %{"content" => content}} = held when is_map(content) ->
        held

      nil ->
        get_msg(state.client, key)

      boxed ->
        get_msg(state.client, key) || boxed
    end
  end

  # The reader's own replies that this read did not carry: each is fetched
  # by key — the `get` the root walk already uses — and kept only when it
  # belongs to this thread, so a key from another conversation never joins
  # the page.
  #
  # Membership is decided by `fork_of?/4`, the same test seating uses. A
  # reply whose `root` names its parent rather than the thread head is in
  # this thread, but not by root equality; only the chain walk that reads
  # the parent's own root tells. Nothing may join the page by one test and
  # then fail another, so both read the same chain: the fetched replies
  # join the window and the page's known messages in `by_key` before the
  # filter runs, which is what lets a chain through them reach the head.
  defp sent_messages(state, window, root_key, known, sent) do
    have = MapSet.new(Enum.map(known, & &1["key"]))

    fetched =
      sent
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(have, &1))
      |> Enum.map(&fetch_msg(state, window, &1))
      |> Enum.filter(&(is_map(&1) and post?(&1)))

    by_key = Map.new(known ++ window ++ fetched, &{&1["key"], &1})
    roots = thread_roots(state)

    Enum.filter(fetched, &fork_of?(&1, by_key, root_key, roots))
  end

  # `known` is what opening this page already fetched — the message the
  # path named and the root — and rides with the window when a reply's
  # chain is walked. A nested reply whose parent the window never carried
  # but this page does hold is still part of the thread, and the feed row
  # that promised it must not open on a page without it.
  defp post_replies(state, window, root_key, known, replies) do
    chain = Enum.uniq_by(replies ++ known ++ window, & &1["key"])

    seat_thread(replies, chain, root_key, thread_roots(state), thread_parents(state))
  end

  # The page's replies in the order a reader follows them: a message, then
  # the answers to it (each subtree whole), then the next sibling. The
  # engine's view lists replies in its own causal order, and the forks it
  # leaves out are only in the window, so trusting either list put a reply
  # above the parent it answers whenever the two orders disagreed — a
  # reader saw an indented answer with nothing over it, then its parent
  # further down. Every reply the thread seats is resolved to its parent
  # first (see `parent_key/1`), so the tree is rebuilt once rather than
  # patched, and a reply whose parent is not on the page stays at the
  # root's level, at the depth the graph remembers when it knows one.
  #
  # `roots` is the persisted thread graph: a window that has aged a nested
  # reply's parent out, or a restart whose engine view answers nothing,
  # still seats the replies the feed row counted, because the graph kept
  # which conversation they belong to. `parents` is the same graph's other
  # half — the message each reply answers — so a reply whose parent is
  # gone from the page keeps the depth it had when the parent was here.
  defp seat_thread(replies, chain, root_key, roots, parents) do
    by_key = Map.new(chain, &{&1["key"], &1})
    have = MapSet.new(replies, & &1["key"])

    forks =
      Enum.filter(chain, fn m ->
        is_binary(m["key"]) and m["key"] != root_key and post?(m) and
          not MapSet.member?(have, m["key"]) and fork_of?(m, by_key, root_key, roots)
      end)

    all = Enum.uniq_by(replies ++ forks, & &1["key"])
    seatable = Map.new(all, &{&1["key"], &1})
    children = Enum.group_by(all, &seat_parent(&1, seatable, root_key))

    {seen, seated} = walk_thread(children, root_key, 0, MapSet.new(), [])

    # A parent cycle no chain can seat from the root: draw those replies
    # at the head's level rather than dropping them.
    rest =
      all
      |> Enum.reject(&MapSet.member?(seen, &1["key"]))
      |> Enum.map(&Map.put(&1, :thread_depth, 0))

    (Enum.reverse(seated) ++ rest)
    |> Enum.map(&put_seat_depth(&1, seatable, roots, parents, root_key))
  end

  # The depth a reply keeps when the page no longer holds the message it
  # answers: the graph remembers that message and, through it, how far
  # under the head it sits. A parent the page does hold already fixed the
  # depth in the walk, and the graph never overrides that.
  defp put_seat_depth(m, by_key, roots, parents, root_key) do
    parent = parent_key(m)

    if is_binary(parent) and parent != root_key and not Map.has_key?(by_key, parent) do
      case walk_depth(parent, roots, parents, root_key, 0, MapSet.new()) do
        hops when is_integer(hops) -> Map.put(m, :thread_depth, hops + 1)
        nil -> m
      end
    else
      m
    end
  end

  # Hops from `key` up to the thread head, walked through the stored
  # parent links. A key the graph places in this thread but has no parent
  # for sits at least one hop under the head. A key the graph cannot place
  # in this thread says nothing at all (`nil`), so the page keeps the
  # depth the seating itself found rather than inventing a deeper one.
  defp walk_depth(key, _roots, _parents, root_key, hops, _seen) when key == root_key, do: hops

  defp walk_depth(key, roots, parents, root_key, hops, seen) do
    cond do
      hops >= @thread_root_depth ->
        hops

      MapSet.member?(seen, key) ->
        hops

      parent = Map.get(parents, key) ->
        walk_depth(parent, roots, parents, root_key, hops + 1, MapSet.put(seen, key))

      Map.get(roots, key) == root_key ->
        hops + 1

      true ->
        nil
    end
  end

  # The message a reply seats under: its parent when that message is in
  # the thread, the root when it is not (or when it names the root).
  defp seat_parent(msg, by_key, root_key) do
    case parent_key(msg) do
      parent when is_binary(parent) ->
        if parent != root_key and Map.has_key?(by_key, parent), do: parent, else: root_key

      _none ->
        root_key
    end
  end

  # The newest message in a reply's branch, the reply itself included.
  # Every message is grouped under exactly one parent, so a walk down from
  # the head never reaches a message twice: a parent cycle has no way in
  # from the root, and the recursion needs no visited set.
  defp latest_reply(children, msg) do
    children
    |> Map.get(msg["key"], [])
    |> Enum.reduce(bump_ts(msg), fn child, latest ->
      max(latest, latest_reply(children, child))
    end)
  end

  # Depth-first, oldest conversation first at each level: a reply is drawn
  # before the answers to it, and an answer is never further up the page
  # than the message it answers. Siblings are ordered by the newest message
  # in their branch rather than by their own timestamps, so a branch that
  # kept being answered stays below an older message that started later and
  # the thread's last row is its newest reply. `seen` ends a parent cycle,
  # and the indentation stops at the root-walk bound however deep the chain
  # runs.
  defp walk_thread(children, key, depth, seen, acc) do
    children
    |> Map.get(key, [])
    |> Enum.sort_by(fn m -> {latest_reply(children, m), bump_ts(m), m["key"]} end)
    |> Enum.reduce({seen, acc}, fn m, {seen, acc} ->
      reply_key = m["key"]

      if MapSet.member?(seen, reply_key) do
        {seen, acc}
      else
        acc = [Map.put(m, :thread_depth, min(depth, @thread_root_depth)) | acc]
        walk_thread(children, reply_key, depth + 1, MapSet.put(seen, reply_key), acc)
      end
    end)
  end

  # The thread's replies, as the page lists them: one row per message and
  # never the thread's head. The engine's view can list the root among the
  # replies, which the page would draw a second time as a depth-0 reply and
  # count as one; the fallback window never holds it. A repeated key is the
  # same message, not another reply.
  #
  # The second element says whether the view answered in full. Only a
  # finished stream counts: a budget that ran out mid-stream, or a view
  # that would not open, leaves the local window's replies, which are
  # whatever one end of the thread this process holds — real messages, but
  # not the whole thread to seat against.
  defp thread_replies(client, window, root_key) do
    local = window_replies(window, root_key)

    # A thread the window already holds one end of is seated from the
    # window if the engine's view is slow; one it holds nothing of waits
    # for the view instead of drawing a root with no answers.
    known? = local != [] or Enum.any?(window, &(&1["key"] == root_key))
    budget = if known?, do: @thread_view_wait_ms, else: @thread_view_wait_unknown_ms

    case fetch_thread(client, root_key, budget) do
      # The view named replies: they are the thread, less the head.
      {:ok, list} when list != [] ->
        {Enum.reject(list, &(&1["key"] == root_key)), true}

      # A view that finished and named nothing answered in full: either the
      # thread has no replies, or the view does not hold this conversation
      # and the window's own rows are what there is to seat. Both are
      # settled. Reading this as unsettled was the inversion: it retried a
      # view that had already answered, and held the drawn thread for the
      # whole sent-reply hold, so a reply the window did carry stayed off
      # the page.
      {:ok, _none} ->
        {local, true}

      # A budget that ran out mid-stream, or a view that would not open:
      # the window's rows are real, but they are not the whole thread.
      :unfinished ->
        {local, false}
    end
  end

  # Membership in this thread: content.fork when the client named it,
  # otherwise the root chain walk the feed rows already use — which is
  # what a fork field left out still reaches — answered from the thread
  # graph when the window no longer holds the chain.
  defp fork_of?(m, by_key, root_key, roots) do
    content(m)["fork"] == root_key or thread_root(m, by_key, roots) == root_key
  end

  # Every reply in the thread, causal order (silkpurse_thread sorts with
  # a real topological pass), ending at the {sync: true} sentinel.
  # `{:ok, list}` is a finished answer; `:unfinished` is one the budget cut
  # short or that never opened, and the caller decides what a partial
  # thread is worth.
  defp fetch_thread(client, root_key, budget) do
    if is_pid(client) and Process.alive?(client) do
      case Client.stream(
             client,
             ["patchwork", "thread", "sorted"],
             [%{"dest" => root_key}],
             self()
           ) do
        {:ok, ref} -> drain_thread(ref, [], deadline(budget))
        _ -> :unfinished
      end
    else
      :unfinished
    end
  catch
    _, _ -> :unfinished
  end

  # The budget is for the whole read, not each frame: an engine that
  # dribbles items without ever closing the stream would otherwise hold
  # the page for the budget per message. A stream still open when it runs
  # out is not the thread — it is as much of the thread as arrived, so it
  # is reported as unfinished rather than passed off as the whole.
  defp drain_thread(ref, acc, deadline) do
    receive do
      {Client, ^ref, {:item, %{"sync" => true}}} -> {:ok, Enum.reverse(acc)}
      {Client, ^ref, {:item, msg}} -> drain_thread(ref, [msg | acc], deadline)
      {Client, ^ref, :done} -> {:ok, Enum.reverse(acc)}
      {Client, ^ref, {:error, _}} -> :unfinished
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :unfinished
    end
  end

  defp deadline(budget), do: System.monotonic_time(:millisecond) + budget

  # get unboxes private content in place (value only, private: true) —
  # the one way to read a private message outside silkpurse's views.
  defp get_msg(client, key, timeout \\ 5_000) do
    if is_pid(client) and Process.alive?(client) do
      Client.call(client, ["get"], [%{"id" => key, "private" => true}], timeout)
      |> get_value(key)
    else
      nil
    end
  catch
    _, _ -> nil
  end

  # A missing message comes back as {:ok, %{"message" => "message not
  # found", "name" => "Error", "stack" => "_"}} — an error map, not a
  # message. Accepting it made fetch_msg/2 stop at a ghost for every key
  # and never fall back to the window, so resolve_root could not walk up
  # to the thread root and a midlevel URL rendered only its own children
  # instead of the full thread. Only a real message value counts.
  defp get_value({:ok, value}, key) when is_map(value) do
    if message_value?(value) do
      %{"key" => key, "value" => value, "timestamp" => value["timestamp"] || 0}
    end
  end

  defp get_value(_reply, _key), do: nil

  defp message_value?(value),
    do: is_binary(value["author"]) or is_map(value["content"])

  # The engine's thread.sorted is what this falls back to, so it holds
  # to what holds there: a reply is a post. An edit keys its own row
  # over the post it revises — it changed that post, it is not another
  # message in the thread.
  defp window_replies(window, root_key) do
    window
    |> Enum.filter(fn m ->
      m["key"] != root_key and post?(m) and content(m)["root"] == root_key
    end)
    |> Enum.sort_by(fn m -> m["value"]["timestamp"] || 0 end)
  end

  # Live health probes for /diagnostics. Each engine view the timeline
  # depends on gets one check: a bounded call against the shared client,
  # scored :ok / :warn / :fail with a human note. Kept deliberately cheap
  # (small limits, short timeouts) so a click on the page never stalls.
  defp run_probes(state) do
    client = state.client
    alive? = is_pid(client) and Process.alive?(client)
    per = Keyword.get(Sidecar.config(), :messages_per_feed, 10)

    # The history probe also samples the first item's key: the get probe
    # fetches that real message, because `get` is a message-key API —
    # asking it for a feed id returns "message not found" on a perfectly
    # healthy engine, which is the false alarm this avoids.
    {stream_probe, sample_key} = stream_count_probe(alive?, client, state.self_id, per)

    %{
      sidecar: Sidecar.status(),
      window: window_summary(state, per),
      probes: [
        stream_probe,
        get_shape_probe(alive?, client, sample_key),
        feed_integrity_probe(alive?, client, state.self_id),
        roots_count_probe(alive?, client, :publicFeed, %{}, false),
        roots_count_probe(alive?, client, :participatingFeed, %{}, false)
      ]
    }
  end

  # createHistoryStream — the per-feed window the whole timeline rests on.
  # Zero items on the account's own feed means nothing is reaching us.
  # Returns {probe, sample_key}.
  defp stream_count_probe(false, _client, _self_id, _per),
    do: {probe(:createHistoryStream, :fail, "no engine client"), nil}

  defp stream_count_probe(true, client, self_id, per) when is_binary(self_id) do
    case count_stream(client, ["createHistoryStream"], [%{"id" => self_id, "limit" => per}]) do
      {:ok, {0, _key}} ->
        {probe(:createHistoryStream, :fail, "0 items on own feed"), nil}

      {:ok, {n, key}} ->
        {probe(:createHistoryStream, :ok, "#{n} items on own feed"), key}

      {:error, reason} ->
        {probe(:createHistoryStream, :fail, error_note(reason)), nil}
    end
  end

  defp stream_count_probe(true, _client, nil, _per),
    do: {probe(:createHistoryStream, :warn, "no self id yet"), nil}

  # The own feed, read as a sequence: a straight run is the proof that
  # one writer has it. A repeat or a hole is a fork, which no later
  # write undoes, so it belongs on a page a reader can look at before it
  # matters — see HighWire.SSB.FeedAudit.
  defp feed_integrity_probe(false, _client, _self_id),
    do: probe(:own_feed_sequence, :warn, "no engine client")

  defp feed_integrity_probe(true, _client, nil),
    do: probe(:own_feed_sequence, :warn, "no self id yet")

  defp feed_integrity_probe(true, client, self_id) do
    case FeedAudit.check(client, self_id) do
      {:ok, %{checked: n, last: last}} ->
        probe(:own_feed_sequence, :ok, "#{n} messages unbroken to #{last}")

      {:fork, %{kind: :duplicate, at: at, checked: n}} ->
        probe(:own_feed_sequence, :fail, "sequence #{at} repeats in the last #{n} messages")

      {:fork, %{kind: :gap, at: at, checked: n}} ->
        probe(:own_feed_sequence, :fail, "sequence #{at} is missing from the last #{n} messages")

      {:error, :no_messages} ->
        probe(:own_feed_sequence, :warn, "no messages on own feed yet")

      {:error, reason} ->
        probe(:own_feed_sequence, :fail, error_note(reason))
    end
  end

  # get — the unbox path, asked of a real message sampled from the own
  # feed. The engine's error-map leak (%{"name" => "Error", …}) is the
  # regression the client now rejects, so this check confirms the fix
  # holds end to end.
  defp get_shape_probe(false, _client, _key),
    do: probe(:get, :fail, "no engine client")

  defp get_shape_probe(true, _client, nil),
    do: probe(:get, :warn, "no own message to fetch yet")

  defp get_shape_probe(true, client, key) do
    case Client.call(client, ["get"], [%{"id" => key, "private" => true}], 5_000) do
      {:ok, %{"author" => _}} ->
        probe(:get, :ok, "returns a real message")

      {:ok, %{"name" => "Error"} = err} ->
        probe(:get, :warn, "engine leaked an error map: #{err["message"]}")

      {:ok, _other} ->
        probe(:get, :warn, "unexpected get shape")

      {:error, reason} ->
        probe(:get, :fail, error_note(reason))
    end
  catch
    _, reason -> probe(:get, :fail, error_note(reason))
  end

  # patchwork.<Feed>.roots — the paged tabs. Zero rows while the engine is
  # up usually means the view index is broken, not that the feed is empty.
  defp roots_count_probe(false, _client, _feed, _extra, _private?),
    do: probe(:feed, :fail, "no engine client")

  defp roots_count_probe(true, client, feed, extra, private?) when is_atom(feed) do
    props = Map.merge(%{"limit" => 1, "reverse" => true}, extra)
    view = ["patchwork", Atom.to_string(feed), "roots"]

    case count_stream(client, view, [props], private?) do
      {:ok, {n, _key}} when n > 0 -> probe(feed, :ok, "#{n} roots")
      {:ok, {0, _key}} -> probe(feed, :fail, "0 roots")
      {:error, reason} -> probe(feed, :fail, error_note(reason))
    end
  end

  # Drain a source stream, counting items and remembering the first
  # item's key until :done / error / timeout.
  defp count_stream(client, name, args, private? \\ false) do
    case Client.stream(client, name, args, self()) do
      {:ok, ref} -> {:ok, drain_count(ref, 0, nil, private?)}
      {:error, reason} -> {:error, reason}
    end
  catch
    _, reason -> {:error, reason}
  end

  defp drain_count(ref, n, key, private?) do
    receive do
      {Client, ^ref, {:item, %{"sync" => true}}} -> {n, key}
      {Client, ^ref, {:item, item}} -> drain_count(ref, n + 1, key || item_key(item), private?)
      {Client, ^ref, :done} -> {n, key}
      {Client, ^ref, {:error, _}} -> {n, key}
    after
      8_000 -> {n, key}
    end
  end

  defp item_key(%{"key" => key}) when is_binary(key), do: key
  defp item_key(_item), do: nil

  # The engine's errors ride as maps carrying message/name/stack; only
  # the message is worth a health page.
  defp error_note(%{"message" => message}) when is_binary(message), do: "error: #{message}"
  defp error_note(reason), do: "error: #{inspect(reason)}"

  defp window_summary(state, per) do
    %{
      per_feed: per,
      follows: length(state.follows),
      acc: length(state.acc),
      messages: length(Map.get(state.messages, :messages, []))
    }
  end

  defp probe(name, level, note), do: %{name: name, level: level, note: note}

  @impl true
  def handle_info({:contact_cache_loaded, contacts}, state) do
    groups = Map.merge(contacts.groups, Map.get(state.collapsed_contacts, :rows, %{}))

    state = %{
      state
      | contact_keys: MapSet.union(contacts.keys, Map.get(state, :contact_keys, MapSet.new())),
        contact_edges: MapSet.union(contacts.edges, Map.get(state, :contact_edges, MapSet.new())),
        collapsed_contacts: %{by_group: groups, rows: groups}
    }

    state = Map.put(state, :contact_cache_ready?, true)

    state =
      if Map.get(state, :contacts_primed?, false) and is_pid(Map.get(state, :client)),
        do: maybe_open_drain(state),
        else: state

    {:noreply, state}
  end

  @impl true
  def handle_info(:connect, state) do
    if Sidecar.status() == :ready do
      connect(state)
    else
      Process.send_after(self(), :connect, 3_000)
      {:noreply, %{state | status: :connecting}}
    end
  end

  def handle_info(:fetch_follows, state) do
    case Client.call(state.client, ["whoami"], []) do
      {:ok, who} ->
        id = who["id"]

        {:ok, ref} =
          Client.stream(
            state.client,
            ["patchwork", "contacts", "stateStream"],
            # live: keep the stream open for {contact => state}
            # deltas — without it silkpurse sends the snapshot and
            # ends, and follow/unfollow never reach the UI.
            [%{"feedId" => id, "live" => true}],
            self()
          )

        # The posting identity's own profile: window authors resolve
        # through finalize, but a just-switched-to identity with
        # nothing in the window never would — ask for it by id.
        _ = ensure_profiles([id])

        {:noreply,
         %{state | status: :loading, self_id: id, contacts_ref: ref, contacts_primed?: false}}

      {:error, reason} ->
        Logger.warning("timeline: whoami failed: #{inspect(reason)}")
        reconnect(state)
    end
  end

  # The contacts stream opens with the full {id => state} dict, then
  # emits single-edge deltas ({contact => state}) as contact messages
  # land (the stream is opened with live: true — without it silkpurse
  # sends the snapshot and ends, and follow/unfollow never reach the
  # UI). The first item therefore replaces the list wholesale and
  # continues the boot sequence where stream :done used to; later items
  # merge. true is a follow, false is a block and null is neither — the
  # engine's legacy friend terms, where block wins over follow. A delta
  # means a follow changed, so reload to re-broadcast the payload
  # promptly.
  def handle_info({Client, ref, {:item, graph}}, %{contacts_ref: ref} = state)
      when is_map(graph) do
    first? = not state.contacts_primed?

    follows0 = if first?, do: [], else: state.follows
    blocked0 = if first?, do: [], else: blocked_ids(state)
    {others, blocked} = merge_contacts(graph, follows0, blocked0)

    # Your own feed is not in the contacts graph — pin it so your own
    # published messages always show up in the timeline. (It cannot be
    # blocked, either: a block of yourself is not a relationship.)
    follows = if is_binary(state.self_id), do: Enum.uniq([state.self_id | others]), else: others

    blocked = blocked |> Enum.uniq() |> Enum.reject(&(&1 == state.self_id))
    state = %{state | follows: follows, blocked: blocked, contacts_primed?: true}

    # A changed follow list is a new ranking input (and the moment that
    # matters most: following a suggested feed should regenerate the
    # list). Hand it off-process only once the contact graph is loaded —
    # before that there is nothing to rank against.
    cast_contacts(state)

    # The rail's contacts are drawn by HighWire.Contacts, which re-draws
    # only when this list actually moves — so feed it the candidates.
    Contacts.cast_contacts(Enum.reject(follows, &(&1 == state.self_id)))

    if first? do
      if follows == [] do
        {:noreply, finalize(state)}
      else
        # Arm the heartbeat here: this path opens windows directly, not
        # through a reload request, and a boot that stalls must still
        # have a timer to retry on.
        {:noreply, state |> Map.put(:status, :loading) |> open_windows() |> ensure_heartbeat()}
      end
    else
      {:noreply, reload_soon(state)}
    end
  end

  def handle_info({Client, ref, :done}, %{contacts_ref: ref} = state) do
    if state.contacts_primed? do
      # A live stream never ends on its own — reconnect reopens it.
      Logger.warning("timeline: contacts stream ended; reconnecting")
      reconnect(state)
    else
      # No item ever arrived (snapshot-only server): keep the old path.
      state = %{state | contacts_ref: nil}

      if state.follows == [] do
        {:noreply, finalize(state)}
      else
        {:noreply, state |> Map.put(:status, :loading) |> open_windows() |> ensure_heartbeat()}
      end
    end
  end

  def handle_info({Client, ref, {:error, reason}}, %{contacts_ref: ref} = state) do
    Logger.warning("timeline: contacts stream failed: #{inspect(reason)}")
    reconnect(state)
  end

  # blobs.ls live tail: newly stored blobs — heal any generated image
  # placeholder by bumping the revision (debounced so a burst of arrivals
  # causes one re-render). The activity/transfer broadcast rides the same
  # debounce: firing it per item flooded every subscribed LiveView with a
  # message per blob, and each one forced a full feed re-render, so a
  # store replay left the window thousands of renders behind.
  def handle_info({Client, ref, {:item, _id}}, %{blob_ls_ref: ref} = state) do
    if state.blob_timer, do: Process.cancel_timer(state.blob_timer)
    now = System.monotonic_time(:millisecond)
    blob_timer = Process.send_after(self(), :rebroadcast, 500)

    {:noreply, %{state | blob_timer: blob_timer, last_net_at: now}}
  end

  def handle_info({Client, ref, :done}, %{blob_ls_ref: ref} = state) do
    {:noreply, %{state | blob_ls_ref: nil}}
  end

  def handle_info({Client, ref, {:error, reason}}, %{blob_ls_ref: ref} = state) do
    state = log_stream_error(state, :window_drop_at, "blobs.ls", reason)
    {:noreply, %{state | blob_ls_ref: nil}}
  end

  # messagesByType("contact"): the store-wide follow-event drain. The
  # per-feed window only carries each author's last N messages and the
  # paged publicFeed never carries contacts at all, so without this
  # drain follow rows would age out of the timeline and disappear.
  def handle_info({Client, ref, {:item, msg}}, %{contact_ref: ref} = state) do
    state = %{state | contact_buf: [msg | state.contact_buf]}

    if length(state.contact_buf) >= @contact_batch do
      {:noreply, fold_contact_batch(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({Client, ref, :done}, %{contact_ref: ref} = state) do
    contact_drained(state)
  end

  def handle_info({Client, ref, {:error, reason}}, %{contact_ref: ref} = state) do
    state = log_stream_error(state, :drain_drop_at, "contact", reason)
    # A filtered pass the engine would not answer must not leave the
    # drain stuck on its cursor: the next pass walks the store, and the
    # folded keys make the messages it has already seen free.
    MessageIndex.clear_cursor("contact")

    # The connection is torn down with the contact pass — the about
    # pass rode the same one, so its ref dangles too.
    state =
      %{state | contact_ref: nil, contact_buf: [], about_ref: nil}
      |> stop_drain_client()
      |> clear_contact_pass()

    {:noreply, state}
  end

  # messagesByType("about"): which feeds the store can speak for — the
  # Suggester's rail filter — and the names and bios the profile page
  # shows. Opened as a live tail like the tombstone/edit drains, so a
  # name published after the pass lands without waiting for a cycle. Ids
  # and names outlive the session in the profile file, so the cursor
  # moves with the items: a boot reads only what this store has not
  # already folded, and the first pass over a store has none.
  #
  # Only the feed's own word for itself, or ours about them, is written:
  # anyone can publish an about naming someone, and a third party's name
  # for a target is not what that target goes by.
  def handle_info({Client, ref, {:item, msg}}, %{about_ref: ref} = state) do
    if MessageIndex.sentinel?(msg) do
      about_drained(%{state | about_snapshot?: false})
    else
      {state, wrote?} = fold_about(state, msg)

      state =
        if wrote? and not state.about_snapshot? do
          refresh_names(state)
        else
          state
        end

      # The item has landed (its id and any trusted fields are written
      # through), so the next boot may start after it. An item with no
      # usable time leaves the cursor where it is.
      advance_cursor("about", [msg])

      {:noreply, state}
    end
  end

  def handle_info({Client, ref, :done}, %{about_ref: ref} = state) do
    # :done is the completeness mark — a pass with zero items means the
    # store holds no abouts at all, which the nil "not read yet" state
    # cannot express. A live tail closed by the peer is reopened by the
    # heartbeat; whatever arrived on a failed pass stays, since every id
    # and every trusted field seen is a fact.
    about_drained(%{
      state
      | about_ref: nil,
        about_snapshot?: true,
        about_ids: state.about_ids || MapSet.new()
    })
  end

  def handle_info({Client, ref, {:error, reason}}, %{about_ref: ref} = state) do
    state = log_stream_error(state, :drain_drop_at, "about", reason)
    # A filtered pass the engine will not answer must not leave the drain
    # resuming from a point it can never ask past: the next pass walks the
    # store, and the ids already on disk make what it sees again cheap.
    MessageIndex.clear_cursor("about")

    {:noreply, refresh_names(%{state | about_ref: nil, about_snapshot?: true})}
  end

  # messagesByType("delete"): the store-wide tombstone stream. A delete
  # is its author asking readers to drop a message, and it never rides
  # the per-feed windows the timeline renders from, so without it a
  # tombstone is invisible. Opened live and kept open: the snapshot
  # carries only what arrived since the index's last cursor, and the tail
  # pushes each new tombstone as it lands.
  def handle_info({Client, ref, {:item, msg}}, %{tombstone_ref: ref} = state) do
    cond do
      MessageIndex.sentinel?(msg) ->
        tombstone_drained(%{state | tombstone_snapshot?: false})

      state.tombstone_snapshot? ->
        {:noreply, %{state | tombstone_buf: [msg | state.tombstone_buf]}}

      true ->
        tombstone_drained(%{state | tombstone_buf: [msg]})
    end
  end

  # A live source has no end of its own (the sentinel closed the backlog
  # already); this is the finite fallback (no owning peer) and a dropped
  # backlog, both of which mean the buffered pass is complete. The live
  # tails reconnect on their own after an error.
  def handle_info({Client, ref, :done}, %{tombstone_ref: ref} = state) do
    tombstone_drained(%{state | tombstone_ref: nil})
  end

  def handle_info({Client, ref, {:error, reason}}, %{tombstone_ref: ref} = state) do
    state = log_stream_error(state, :drain_drop_at, "tombstone", reason)
    {:noreply, %{state | tombstone_ref: nil, tombstone_snapshot?: true}}
  end

  # messagesByType("post-edit"): the store-wide edit stream, so an edit
  # of a post that has aged out of the window still threads where it
  # belongs. Same live shape as the tombstone stream.
  def handle_info({Client, ref, {:item, msg}}, %{edit_ref: ref} = state) do
    cond do
      MessageIndex.sentinel?(msg) ->
        edit_drained(%{state | edit_snapshot?: false})

      state.edit_snapshot? ->
        {:noreply, %{state | edit_buf: [msg | state.edit_buf]}}

      true ->
        edit_drained(%{state | edit_buf: [msg]})
    end
  end

  def handle_info({Client, ref, :done}, %{edit_ref: ref} = state) do
    edit_drained(%{state | edit_ref: nil})
  end

  def handle_info({Client, ref, {:error, reason}}, %{edit_ref: ref} = state) do
    state = log_stream_error(state, :drain_drop_at, "edit", reason)
    {:noreply, %{state | edit_ref: nil, edit_snapshot?: true}}
  end

  # patchwork.publicFeed.latest: the engine's append push. Each item is a
  # full {key, value, timestamp} message — a superset of a window row, so
  # it merges and threads exactly like one (the extra rootId/root fields
  # are ignored by the builders). Only followed feeds' items join: the
  # tail is store-wide (publicFeed's scope is empty), while the window is
  # one createHistoryStream per followed feed. This is what lets the
  # reload heartbeat be long — a peer's post lands here the moment the
  # engine ingests it, rather than on the next full window re-fetch.
  def handle_info({Client, ref, {:item, msg}}, %{latest_ref: ref} = state) do
    # Games ride the same tail: the store files the message and tells its own
    # subscribers, which is how a move reaches a board without the timeline's
    # reload heartbeat. It is a cast, so a slow disk never stalls this stream.
    Backgammon.Store.observe(msg)
    Chess.Store.observe(msg)

    if msg["value"]["author"] in state.follows do
      state = %{state | acc: [msg | state.acc]}

      if state.status == :ok and map_size(state.pending) == 0 do
        {:noreply, finalize(state)}
      else
        {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  # A live source has no end of its own; a `:done` is the finite fallback
  # (no owning peer) and an error is a dropped connection. Either way the
  # ref clears and a reopen is armed at once: the heartbeat bounds
  # freshness, not liveness, so waiting for it would freeze the timeline
  # for up to @reload_ms.
  def handle_info({Client, ref, :done}, %{latest_ref: ref} = state) do
    {:noreply, drop_latest(state)}
  end

  def handle_info({Client, ref, {:error, reason}}, %{latest_ref: ref} = state) do
    state = log_stream_error(state, :window_drop_at, "latest", reason)
    {:noreply, drop_latest(state)}
  end

  # The reopen that drop armed. The first attempt comes a second later;
  # each one that still finds no tail doubles the delay up to the cap.
  # Already open means a reload beat it there, and no viewer means
  # activation will open the tail alongside the window — either way there
  # is nothing to do but clear the timer. A stale generation has the same
  # answer: a viewer left, and activate/1 re-armed the world.
  def handle_info({:reopen_latest, gen, attempt}, %{gen: current} = state)
      when gen == current do
    state = Map.put(state, :latest_retry_timer, nil)

    if latest_open?(state) or not active?(state) do
      {:noreply, state}
    else
      state = open_latest(state)

      if latest_open?(state) do
        {:noreply, state}
      else
        {:noreply, schedule_latest_retry(state, attempt + 1)}
      end
    end
  end

  def handle_info({:reopen_latest, _stale, _attempt}, state), do: {:noreply, state}

  def handle_info(:rebroadcast, state) do
    # One activity broadcast per debounce window, alongside the revision
    # bump — not one per blob (see the blobs.ls tail above).
    state = note_net_activity(state, System.monotonic_time(:millisecond))
    rev = state.blob_rev + 1
    # Map.put, not an update: a session that opened on the cached first
    # screen holds a payload with no revision in it yet.
    payload = Map.put(state.messages, :blob_rev, rev)
    # While connecting the page is not live yet: a broadcast would make it
    # read as ready. The first payload carries the new revision instead.
    if state.status == :ok, do: broadcast_updated(payload)
    {:noreply, %{state | messages: payload, blob_rev: rev, blob_timer: nil}}
  end

  # gossip.peers refresh for the /network dashboard — a cheap local
  # sync RPC — and a read-back of the "Whom to follow" rows, which
  # HighWire.Suggester ranks off-process from the contact drain
  # (Suggest.rank/5; the engine has no whoToFollow RPC). The dashboard
  # stays hidden on engines predating its RPC (the call answers `true`,
  # which the branch does not accept).
  def handle_info({:network, gen}, %{gen: current} = state) when gen == current do
    state = %{state | network_timer: nil}
    old_net = Map.get(state, :network)
    previous = connections_of(old_net)
    now = System.monotonic_time(:millisecond)
    state = ensure_manifest(state)

    new_net =
      fetch_network(
        Map.get(state, :client),
        Map.get(state, :peer_meta, %{}),
        Map.get(state, :manifest) || :unknown
      )

    cache_connections(new_net)
    state = Map.put(state, :network, new_net)
    connections = connections_of(state.network)

    # A peer joined or left — the rail badge's flare rides this event.
    # The poll itself is not activity: bumping last_net_at every 11s
    # would turn transfer_status's 2.5s window into a heartbeat that
    # fires whether or not anything moved.
    state =
      if connections != previous do
        broadcast_gossip(%{connected: length(connections)})
        note_net_activity(state, now, gossip: true)
      else
        state
      end

    # Update peer meta with recency
    state = update_peer_recency(state, old_net, new_net)

    # Suggestion rows are ranked off-process (HighWire.Suggester) and
    # read back here; the rail only needs them when they actually move,
    # so a fresh read that differs from the last payload rebroadcasts.
    # The rail's contacts are drawn just as asynchronously
    # (HighWire.Contacts), and a payload built before the draw lands
    # would otherwise wait for a finalize that may never come.
    old = Map.get(state, :suggestions, [])
    fresh = suggestions(state)
    old_contacts = Map.get(state.messages, :contacts, [])
    fresh_contacts = Contacts.get_contacts()
    moved? = fresh != old or fresh_contacts != old_contacts

    state =
      if moved? and state.status == :ok do
        payload =
          state.messages
          |> Map.put(:suggestions, fresh)
          |> Map.put(:contacts, fresh_contacts)

        broadcast_updated(payload)
        %{state | suggestions: fresh, messages: payload}
      else
        %{state | suggestions: fresh}
      end

    # 11 — prime seconds, so the poll never lines up with the 7s tick.
    {:noreply, schedule_network(state, 11_000)}
  end

  def handle_info({:network, _stale}, state), do: {:noreply, state}

  # The rail refresh's short sync: same compare-and-rebroadcast as the
  # network poll's suggestion read, polled briefly until the fresh rows
  # land (or the window closes and the poll takes over).
  def handle_info({:suggestions_sync, tries}, state) do
    fresh = suggestions(state)

    cond do
      fresh != Map.get(state, :suggestions, []) ->
        payload = Map.put(state.messages, :suggestions, fresh)
        # While connecting there is no broadcast: the event means the
        # timeline is live. Keep the rows so the first payload carries
        # them and new mounts read the same screen.
        if state.status == :ok, do: broadcast_updated(payload)
        {:noreply, %{state | suggestions: fresh, messages: payload}}

      tries > 0 ->
        {:noreply, schedule_suggestions_sync(state, tries - 1)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:reload, gen}, %{gen: current} = state) when gen == current do
    state = %{state | reload_timer: nil}
    state = maybe_reload(state)
    {:noreply, schedule_reload(state, @reload_ms)}
  end

  def handle_info({:reload, _stale}, state), do: {:noreply, state}

  # A page a caller is still waiting on — a profile's or a feed tab's.
  # Its rows are read here rather than inside the call that asked for
  # them, because that call has already returned: they land whenever the
  # shared connection gets to them, and the answer goes out with the page
  # — filled, ended, refused, or timed out, never as an empty page
  # dressed in a failure's place.
  def handle_info({Client, ref, {:item, msg}}, %{pages: pages} = state)
      when is_map_key(pages, ref) do
    page = Map.fetch!(pages, ref)
    acc = [msg | page.acc]

    if page_full?(acc, page.limit) do
      # The page is answered the moment it fills, but its stream is still
      # open: the engine offers more rows than the page asked for, and the
      # surplus keeps landing after the ref is forgotten. The ref is
      # remembered here for the same reason a timeout remembers it — the
      # rows arrive to nothing and must not log one "stray" apiece. The
      # entry goes when the stream's own :done/:error lands.
      state = remember_abandoned(state, ref)
      {:noreply, answer_page(state, ref, page.build.(Enum.reverse(acc), page.model))}
    else
      {:noreply, put_in(state.pages[ref], %{page | acc: acc})}
    end
  end

  def handle_info({Client, ref, :done}, %{pages: pages} = state)
      when is_map_key(pages, ref) do
    page = Map.fetch!(pages, ref)
    {:noreply, answer_page(state, ref, page.build.(Enum.reverse(page.acc), page.model))}
  end

  def handle_info({Client, ref, {:error, reason}}, %{pages: pages} = state)
      when is_map_key(pages, ref) do
    page = Map.fetch!(pages, ref)
    {:noreply, answer_page(state, ref, page_error(page.what, {:stream, reason}))}
  end

  # The backstop for rows that never come: the caller has been waiting
  # since the ask, and a stream that opened and then went silent owes it a
  # refusal it can ask again against. The stream itself cannot be
  # cancelled, so its ref is remembered here: the rows still queued behind
  # this timeout land later, and are dropped without a word rather than
  # one "stray" log line apiece.
  def handle_info({:page_timeout, ref}, %{pages: pages} = state)
      when is_map_key(pages, ref) do
    page = Map.fetch!(pages, ref)
    state = remember_abandoned(state, ref)
    {:noreply, answer_page(state, ref, page_error(page.what, :timeout))}
  end

  # feed history items
  # The chess the network already carries, in the format it was published
  # The store-wide game drains. Each is a live tail whose first pass is a
  # whole-store walk: items are buffered until the sentinel closes it, so
  # one fold answers the walk, and each item folds on its own afterwards.
  # The two games differ in their type and their store, nothing else, so
  # the clause matches either ref and hands the work to one shape.
  def handle_info({Client, ref, {:item, msg}}, state) do
    case game_kind(state, ref) do
      nil -> other_item(state, ref, msg)
      :chess -> chess_item(state, ref, msg)
      kind -> single_game_item(state, kind, msg)
    end
  end

  def handle_info({Client, ref, :done}, state) do
    case game_kind(state, ref) do
      nil -> feed_done(forget_abandoned(state, ref), ref, :done)
      :chess -> chess_done(state, ref)
      kind -> game_backfilled(state, kind)
    end
  end

  def handle_info({Client, ref, {:error, reason}}, state) do
    case game_kind(state, ref) do
      nil ->
        state = log_stream_error(state, :window_drop_at, "feed", reason)
        feed_done(forget_abandoned(state, ref), ref, :error)

      :chess ->
        Logger.debug("timeline: chess drain failed: #{inspect(reason)}")
        {:noreply, close_chess(state)}

      kind ->
        Logger.debug("timeline: #{kind} drain failed: #{inspect(reason)}")

        {:noreply,
         state
         |> stop_game_client(game_client_field(kind))
         |> Map.put(game_ref_field(kind), nil)
         |> Map.put(game_buf_field(kind), [])}
    end
  end

  # the client died under us (sidecar restart, socket drop): reconnect
  def handle_info({:EXIT, pid, _reason}, %{client: pid} = state) do
    reconnect(%{state | client: nil})
  end

  # the dedicated drain connection died mid-pass: drop the dangling
  # refs (both passes ride it) so the next reload can re-dial instead
  # of blocking either drain.
  def handle_info({:EXIT, pid, _reason}, %{drain_client: pid} = state) do
    {:noreply,
     state
     |> Map.merge(%{drain_client: nil, contact_ref: nil, contact_buf: [], about_ref: nil})
     |> clear_contact_pass()}
  end

  # the dedicated pages connection died under us (sidecar restart,
  # socket drop): its pages' rows are not coming, so their callers are
  # refused now — and the ref clears, so the next page asked for dials
  # a fresh connection rather than waiting on a dead one.
  def handle_info({:EXIT, pid, _reason}, %{pages_client: pid} = state) do
    {:noreply, fail_pages(%{state | pages_client: nil}, pid, :offline)}
  end

  # a dedicated game connection died: clear its ref so the next reload
  # dials a fresh one rather than streaming on a dead client.
  def handle_info({:EXIT, pid, _reason}, %{backgammon_client: pid} = state) do
    {:noreply, %{state | backgammon_client: nil, backgammon_ref: nil, backgammon_buf: []}}
  end

  # The chess drains share one connection: when it dies, every source's ref
  # and buffer goes with it, so the next reload dials a fresh one rather than
  # streaming on a dead client.
  def handle_info({:EXIT, pid, _reason}, state) do
    if Map.get(state, :chess_client) == pid do
      {:noreply, close_chess(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    if Map.get(state.active, pid) == ref do
      active = Map.delete(state.active, pid)
      state = %{state | active: active}
      {:noreply, if(map_size(active) == 0, do: deactivate(state), else: state)}
    else
      {:noreply, state}
    end
  end

  # The async profile pass: merge into whatever payload is current and
  # re-broadcast so names and avatars fill in without a full reload.
  def handle_info({:profiles_fetched, fetched}, state) do
    state = %{state | profile_fetching?: false}

    # Fetched ids leave the wants set; ids the fetch missed stay
    # parked for the next finalize or ensure to retry. (No re-kick
    # here: a hard-failing id would hot-loop the fetch worker.)
    wants =
      state
      |> Map.get(:profile_wants, MapSet.new())
      |> MapSet.difference(MapSet.new(Map.keys(fetched)))

    state = Map.put(state, :profile_wants, wants)

    if map_size(fetched) == 0 do
      {:noreply, state}
    else
      profiles =
        state.messages
        |> Map.get(:profiles, %{})
        |> Map.merge(fetched)
        |> Profile.with_names()

      payload = %{state.messages | profiles: profiles}
      # Same rule as :rebroadcast: no broadcast until the timeline is live.
      if state.status == :ok, do: broadcast_updated(payload)
      {:noreply, %{state | messages: payload}}
    end
  end

  # The engine's word on a publish (see @publish_wait_ms): this is the
  # answer the composer is waiting on, so it settles into the window and
  # goes to the page, not into the log. An answer no publish is waiting on
  # left its caller behind long ago, and there is nothing to settle.
  def handle_info({tag, reply}, state) when is_reference(tag) do
    case Map.pop(state.publish_waits, tag) do
      {nil, _waits} ->
        {:noreply, state}

      {{content, from, timer}, waits} ->
        Process.cancel_timer(timer)
        {answer, state} = settle_publish(%{state | publish_waits: waits}, content, reply)
        GenServer.reply(from, answer)
        {:noreply, state}
    end
  end

  # The long stop on a publish no engine answered. The page is told the
  # store did not answer — not that the reply failed — and the thread is
  # read again, since the message may still have been appended.
  def handle_info({:publish_overdue, tag}, state) do
    case Map.pop(state.publish_waits, tag) do
      {nil, _waits} ->
        {:noreply, state}

      {{_content, from, _timer}, waits} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | publish_waits: waits} |> reload_soon()}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Fold one contacts item into the follow/block lists. The first item is
  # the whole graph (caller passes empty lists); later items are
  # single-edge deltas. Following and blocking are independent edges
  # between the same pair, so each keeps its own list: a block must not
  # read as a follow, and unblocking must not mint one.
  defp merge_contacts(graph, follows, blocked) do
    Enum.reduce(graph, {follows, blocked}, fn
      {id, state}, {f, b} when is_binary(id) ->
        if FeedId.valid?(id) do
          case state do
            true -> {[id | f], List.delete(b, id)}
            false -> {List.delete(f, id), [id | b]}
            _neither -> {List.delete(f, id), List.delete(b, id)}
          end
        else
          {f, b}
        end

      _other, acc ->
        acc
    end)
  end

  # Items from a ref this process did not remember: rows still arriving for
  # a page it is waiting on are collected, rows from a page that timed out
  # are dropped without a word, and anything else is a stray.
  defp other_item(state, ref, msg) do
    cond do
      Map.has_key?(state.pending, ref) ->
        {:noreply, %{state | acc: [msg | state.acc]}}

      MapSet.member?(abandoned(state), ref) ->
        {:noreply, state}

      true ->
        Logger.debug("timeline: stray item dropped ref=#{inspect(ref)}")
        {:noreply, state}
    end
  end

  defp single_game_item(state, kind, msg) do
    snapshot? = Map.get(state, game_snapshot_field(kind), true)

    cond do
      MessageIndex.sentinel?(msg) ->
        game_backfilled(Map.put(state, game_snapshot_field(kind), false), kind)

      snapshot? ->
        buf = Map.get(state, game_buf_field(kind), [])
        {:noreply, Map.put(state, game_buf_field(kind), [msg | buf])}

      true ->
        game_drained(Map.put(state, game_buf_field(kind), [msg]), kind)
    end
  end

  # A chess drain is one source: the `chess/*` namespace, a network type, or
  # one of its `ssb_`-prefixed spellings. The source a ref belongs to is what
  # tells a message which buffer it goes in; the stream itself carries one
  # type, and each source owns its own cursor.
  defp chess_item(state, ref, msg) do
    case chess_source(state, ref) do
      nil ->
        Logger.debug("timeline: chess item on an unclaimed ref dropped")
        {:noreply, state}

      source ->
        cond do
          MessageIndex.sentinel?(msg) ->
            chess_backfilled(state, source)

          Map.get(state, chess_snapshot_field(source), true) ->
            buf = Map.get(state, chess_buf_field(source), [])
            {:noreply, Map.put(state, chess_buf_field(source), [msg | buf])}

          true ->
            {:noreply, chess_drained(Map.put(state, chess_buf_field(source), [msg]), source)}
        end
    end
  end

  defp chess_backfilled(state, source) do
    state = Map.put(state, chess_snapshot_field(source), false)

    case Map.get(state, chess_buf_field(source), []) do
      [] -> {:noreply, state}
      _buf -> {:noreply, chess_drained(Map.put(state, chess_buf_field(source), []), source)}
    end
  end

  # The stream closed: what it buffered is folded, and its ref cleared so
  # the next reload opens a fresh one.
  defp chess_done(state, ref) do
    case chess_source(state, ref) do
      nil ->
        {:noreply, state}

      source ->
        state = Map.put(state, chess_ref_field(source), nil)

        state =
          if Map.get(state, :chess_ref) == ref,
            do: Map.put(state, :chess_ref, nil),
            else: state

        state =
          case Map.get(state, chess_buf_field(source), []) do
            [] -> state
            _buf -> chess_drained(state, source)
          end

        # The walk is done, so the live tail can open: everything published
        # from here on rides it, and the next reload resumes the walk from
        # the cursor this pass advanced.
        {:noreply, open_chess_tail(state, source)}
    end
  end

  defp game_backfilled(state, kind) do
    case Map.get(state, game_buf_field(kind), []) do
      [] -> {:noreply, state}
      _buf -> game_drained(Map.put(state, game_buf_field(kind), []), kind)
    end
  end

  # One completed pass for a single-type game (e.g., backgammon): the games
  # fold into their store, and the cursor moves past what was read so the
  # next boot resumes where this one ended.
  defp game_drained(state, kind) do
    items = Map.get(state, game_buf_field(kind), [])

    store = game_store(kind)
    Enum.each(items, &store.observe/1)
    advance_cursor(game_type(kind), items)

    {:noreply, state}
  end

  # One completed pass for a chess source: every message goes to the store
  # that owns its format, and the source's cursor moves past what was read so
  # the next boot resumes where this one ended.
  defp chess_drained(state, source) do
    items = Map.get(state, chess_buf_field(source), [])

    Enum.each(items, &Chess.observe/1)
    advance_cursor(source, items)

    Map.put(state, chess_buf_field(source), [])
  end

  defp game_kind(state, ref) do
    cond do
      ref != nil and ref == Map.get(state, :backgammon_ref) -> :backgammon
      ref != nil and chess_source(state, ref) != nil -> :chess
      true -> nil
    end
  end

  # The source a stream ref belongs to, or nil for a ref that is not a chess
  # drain.
  defp chess_source(state, ref) do
    Enum.find(@chess_sources, fn source -> Map.get(state, chess_ref_field(source)) == ref end)
  end

  # Every chess drain rides one connection, so its death takes every source's
  # ref and buffer with it — the next reload dials a fresh one.
  defp close_chess(state) do
    state =
      Enum.reduce(@chess_sources, state, fn source, state ->
        state
        |> Map.put(chess_ref_field(source), nil)
        |> Map.put(chess_buf_field(source), [])
        |> Map.put(chess_snapshot_field(source), true)
      end)

    state |> Map.put(:chess_ref, nil) |> Map.put(:chess_client, nil)
  end

  defp game_store(:backgammon), do: Backgammon.Store
  defp game_store(:chess), do: Chess.Store

  defp game_type(:backgammon), do: @backgammon_type
  # For chess, we use the individual types for the drains, but the cursor
  # is advanced per type.
  defp game_type(:chess), do: @chess_types |> List.first()

  defp game_ref_field(kind), do: :"#{kind}_ref"
  defp game_buf_field(kind), do: :"#{kind}_buf"
  defp game_snapshot_field(kind), do: :"#{kind}_snapshot?"
  defp game_client_field(kind), do: :"#{kind}_client"

  # For chess drains, the fields are per-source.
  defp chess_ref_field(source), do: :"chess_#{source}_ref"
  defp chess_buf_field(source), do: :"chess_#{source}_buf"
  defp chess_snapshot_field(source), do: :"chess_#{source}_snapshot?"

  # The rail's "Whom to follow" rows, with the feeds this account blocks
  # taken out. The ranking drops blocked feeds before it cuts its pool
  # (Suggest.candidates/5), so fresh rows never contain one; this edge
  # filter is what covers the rows loaded from the disk cache at startup,
  # which were ranked before the current block list was known. It also
  # keeps a block applied immediately — a refresh cannot offer back the
  # feed the reader just blocked, even if a re-rank has not run yet.
  defp suggestions(state),
    do: reject_covered(Suggester.get_suggestions(), state.follows, blocked_ids(state))

  # The rail's rows are "whom to follow": anyone this list now covers is
  # answered already, whether the edge came from the graph, from a press
  # a moment ago, or from the cache the rows were ranked against before
  # either was known.
  defp reject_covered(rows, follows, blocked),
    do: Enum.reject(rows, &(&1["id"] in (follows ++ blocked)))

  defp blocked_ids(state), do: Map.get(state, :blocked, [])

  defp connections_of(%{"connections" => connections}) when is_list(connections), do: connections
  defp connections_of(_), do: []

  defp broadcast_gossip(payload) do
    Phoenix.PubSub.broadcast(HighWire.PubSub, @gossip, {__MODULE__, :gossip, payload})
  end

  # -- transfer activity ------------------------------------------------

  # A blob landed or the peer set moved: bump the window and push the
  # new status on the timeline topic, so the header's indicator lights
  # without anyone having to ask for it first.
  defp note_net_activity(state, now, opts \\ []) do
    state = %{state | last_net_at: now}
    state = if Keyword.get(opts, :gossip), do: %{state | last_gossip_at: now}, else: state

    Phoenix.PubSub.broadcast(
      HighWire.PubSub,
      @topic,
      {__MODULE__, :transfer, transfer_status(state, System.monotonic_time(:millisecond))}
    )

    state
  end

  # The one way the feed payload goes out: shadow what pages read
  # synchronously — the rail is a function component with no process to
  # ask, and the identity page wants its own feeds' names whether or
  # not they still hold a window seat — *before* telling anyone to
  # look, so a subscriber's render reads a table already current.
  defp broadcast_updated(payload) do
    Profile.put_all(payload.profiles)
    Profile.put_rev(payload.blob_rev)
    Phoenix.PubSub.broadcast(HighWire.PubSub, @topic, {__MODULE__, :updated, payload})
  end

  # How recently the engine reported network activity. The window is what
  # the header's indicator rides, so the polled answer and the broadcast
  # that turns the indicator on read it from the same place.
  defp transfer_status(state, now) do
    active? =
      case state.last_net_at do
        nil -> false
        t -> now - t < 2500
      end

    %{last_net_at: state.last_net_at, last_gossip_at: state.last_gossip_at, active?: active?}
  end

  # -- flow --------------------------------------------------------------
  defp maybe_reload(state) do
    cond do
      # Boot stalled mid-sequence: a stream that failed to open (or a
      # contacts snapshot that never arrived) would otherwise leave the
      # app on an empty payload forever, with no reload request armed to
      # recover it. Re-open the window once follows are known; re-dial
      # when the contacts stream never primed.
      stalled_boot?(state) ->
        resume_boot(state)

      # Streams are already in flight: come back shortly rather than
      # losing this request to the heartbeat. A publish's refresh
      # must not wait out a full tick to show up on screen.

      map_size(state.pending) != 0 ->
        schedule_reload(state, 400)

      state.status != :ok ->
        state

      state.follows == [] ->
        state

      not (is_pid(state.client) and Process.alive?(state.client)) ->
        state

      true ->
        open_windows(%{state | done_count: 0})
    end
  catch
    _, _ -> state
  end

  defp stalled_boot?(state) do
    state.status == :loading and map_size(state.pending) == 0
  end

  defp resume_boot(state) do
    if state.contacts_primed? do
      open_windows(%{state | done_count: 0})
    else
      reset_connection(state)
    end
  end

  defp connect(state) do
    secret = Path.join(HighWire.ssb_dir(), "secret")

    # The sidecar knows its port before the engine it spawned can answer:
    # dialling that window is a refused socket, logged as a failed connect
    # on every retry. Ready is the gate.
    if File.exists?(secret) and Sidecar.status() == :ready do
      case start_client(secret) do
        {:ok, client} ->
          send(self(), :fetch_follows)
          blob_ls_ref = open_blob_tail(client)
          {:noreply, %{state | status: :connecting, client: client, blob_ls_ref: blob_ls_ref}}

        {:error, reason} ->
          Logger.debug("timeline: connect failed: #{inspect(reason)}")
          schedule_reconnect()
          {:noreply, %{state | status: :connecting}}
      end
    else
      schedule_reconnect()
      {:noreply, %{state | status: :connecting}}
    end
  end

  # Live tail of newly stored blobs — the healing signal for generated
  # placeholders (a failure here just disables healing, never the app).
  defp open_blob_tail(client) do
    case Client.stream(client, ["blobs", "ls"], [%{"old" => false}], self()) do
      {:ok, ref} -> ref
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp start_client(secret) do
    keys = Keys.load!(secret)

    Client.start_link(
      port: Sidecar.port(),
      remote_pk: keys.public,
      net_id: Base.decode64!(Sidecar.net_id()),
      keys: keys
    )
  rescue
    e -> {:error, e}
  end

  # Open the per-follow window streams plus the store-wide contact
  # drain. The drain is separate because contact messages never enter
  # the paged publicFeed (silkpurse_threads classifies them `ignore`)
  # and only the last `messages_per_feed` of each feed ever reach the
  # window — without it, follow rows age out of the timeline and
  # vanish. One drain at a time: a reload while one is still flying
  # skips reopening it, and the drain's :done/:error clears the ref.
  defp open_windows(state) do
    # A fresh window gets a fresh look at parents the last one could not
    # read: a peer that was offline may answer now, and the gap is worth
    # one retry per reload rather than a permanent give-up.
    state = %{state | pending: open_feeds(state), acc: []}
    state = Map.put(state, :adopt_tried, MapSet.new())

    maybe_open_drain(state)
  catch
    _, _ -> state
  end

  # The drain streams the entire contact table (200k+ items, tens of
  # seconds). On the shared client those ordered box-stream frames sit
  # ahead of every cursor page and starve it past the 10s page timeout
  # — tabs fall back to window-only rows. So the drain gets its own SHS
  # connection, and a completed pass is not repeated until
  # @drain_refresh_ms later.
  defp maybe_open_drain(state) do
    state =
      if state.contact_ref == nil and drain_due?(state) and
           Map.get(state, :contact_cache_ready?, true) do
        open_drain(state)
      else
        state
      end

    # The about pass rides the same cycle but keeps its own slot: a
    # stalled or failed pass must never hold up the contact drain, and
    # the contact drain must never hold one up either. It is a live tail,
    # so once open it needs no re-walk; a `nil` ref means one is not open
    # yet (boot, or a drop to reconnect).
    state = open_once(state, :about_ref, &open_about_drain/1)

    # Tombstones and edits are live tails, opened once and kept open:
    # the snapshot carries only what arrived since the index's cursor,
    # so there is nothing to re-walk on a heartbeat.
    state = open_once(state, :tombstone_ref, &open_tombstone_drain/1)
    state = open_once(state, :edit_ref, &open_edit_drain/1)

    # The append push: opened once and kept open, like the tails above.
    # This is what carries a peer's new post while the heartbeat is long.
    # Read through Map.get, not the dot: handlers also run against
    # hand-built state in tests, which may not carry the field.
    state = open_once(state, :latest_ref, &open_latest/1)

    # The game backlogs, also live tails: each store is walked once per
    # boot, then the same ref carries every challenge and move published
    # after it, so a game in flight here is never missed.
    _ = open_once(state, :backgammon_ref, &open_backgammon/1)
    _ = open_once(state, :chess_ref, &open_chess/1)
  catch
    _, _ -> state
  end

  # A live tail is opened once and kept open: a ref that is missing means one
  # is not open yet — boot, a drop to reconnect, or a pass that found nothing
  # to stream.
  defp open_once(state, field, opener) do
    if Map.get(state, field) == nil, do: opener.(state), else: state
  end

  defp open_drain(state) do
    {client, state} = drain_endpoint(state)

    with true <- is_pid(client),
         {:ok, ref} <- Client.stream(client, ["messagesByType"], [contact_args()], self()) do
      %{state | contact_ref: ref, contact_buf: []} |> clear_contact_pass()
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  # Where the pass starts. The folded keys and collapsed rows are on
  # disk, so the store's whole contact history is walked once rather
  # than on every boot: a cursor means the snapshot carries only what
  # arrived since the last pass. With no cursor — the first run after
  # this cache existed — the snapshot carries it all, as before.
  @doc false
  def contact_args do
    case MessageIndex.cursor("contact") do
      ts when is_integer(ts) -> %{"type" => "contact", "old" => true, "gt" => ts}
      _ -> %{"type" => "contact", "old" => true}
    end
  end

  # messagesByType("about"): the rail's feed filter and the names/bios the
  # read model owns. Same dedicated connection as the contact pass, but a
  # live tail. Names and ids survive a session in the profile file, so the
  # snapshot resumes from the drain's cursor — carried on `gt` — and only
  # the abouts that landed since are read; a store the drain has never
  # read has no cursor and is walked whole, once.
  defp open_about_drain(state) do
    {client, state} = drain_endpoint(state)
    args = live_by_type("about", MessageIndex.cursor("about"))

    with true <- is_pid(client),
         {:ok, ref} <- Client.stream(client, ["messagesByType"], args, self()) do
      %{state | about_ref: ref, about_snapshot?: true}
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  # messagesByType("delete"): the honoured tombstones. Opened as a live
  # tail — the snapshot is bounded by the index's cursor, so a restart
  # carries only what arrived while the timeline was not running, and
  # the tail then pushes each new tombstone as it lands.
  defp open_tombstone_drain(state) do
    {client, state} = drain_endpoint(state)
    args = live_by_type("delete", MessageIndex.cursor("delete"))

    with true <- is_pid(client),
         {:ok, ref} <- Client.stream(client, ["messagesByType"], args, self()) do
      %{state | tombstone_ref: ref, tombstone_buf: [], tombstone_snapshot?: true}
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  # messagesByType("post-edit"): the store-wide edits. Same live shape;
  # an edit's target may long since have left the window.
  defp open_edit_drain(state) do
    {client, state} = drain_endpoint(state)
    args = live_by_type("post-edit", MessageIndex.cursor("post-edit"))

    with true <- is_pid(client),
         {:ok, ref} <- Client.stream(client, ["messagesByType"], args, self()) do
      %{state | edit_ref: ref, edit_buf: [], edit_snapshot?: true}
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  # patchwork.publicFeed.latest: the engine's append push. Every new
  # thread event (a root or a reply) is pushed to this live source as it
  # lands, so a peer's post reaches the timeline here rather than waiting
  # out the reload heartbeat — which is what lets that heartbeat be long.
  #
  # It rides the owner connection: the manifest marks it owner class, and
  # unlike the drains it has no snapshot to walk (silkpurse_threads sends
  # {live_source, [], ...}), so it cannot starve the shared connection
  # the way the contact table's backlog does. A nil ref means one is not
  # open yet — boot, or a drop to reconnect.
  defp open_latest(state) do
    with true <- is_pid(state.client) and Process.alive?(state.client),
         {:ok, ref} <-
           Client.stream(state.client, ["patchwork", "publicFeed", "latest"], [], self()) do
      # Map.put, not %{state | …}: handlers also run against hand-built
      # state in tests (and a process started before this field existed),
      # which may not carry the key. Cancelling the pending reopen here
      # matters: a reload that reopened the tail first must not leave a
      # timer armed, or the next drop would find one and never arm again.
      state
      |> Map.put(:latest_ref, ref)
      |> cancel_timer(:latest_retry_timer)
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  # The tail is open. Read through Map.get, not the dot: handlers also
  # run against hand-built state in tests, which may not carry the field.
  defp latest_open?(state), do: Map.get(state, :latest_ref) != nil

  # The game backlogs ride a connection of their own, for the reason the
  # contact drain has one: a store-wide game walk is ordered frames ahead
  # of every window stream on a shared connection, and it would starve them
  # past their timeout.

  defp game_endpoint(state, field) do
    drain = Map.get(state, :drain_client)

    cond do
      connected?(Map.get(state, field)) ->
        {Map.get(state, field), state}

      # Tests, and any config that keeps its drains on one socket: reuse
      # the drain connection rather than the shared one, since the fault
      # this guards against is a store-wide walk sitting ahead of the
      # window streams. The shared client is the last resort.
      Keyword.get(Sidecar.config(), :drain_connection, true) == false ->
        if connected?(drain), do: {drain, state}, else: {state.client, state}

      not is_pid(state.client) ->
        {nil, state}

      true ->
        dial_game(state, field)
    end
  end

  defp connected?(pid), do: is_pid(pid) and Process.alive?(pid)

  defp dial_game(state, field) do
    secret = Path.join(HighWire.ssb_dir(), "secret")

    if File.exists?(secret) do
      case start_client(secret) do
        {:ok, client} -> {client, Map.put(state, field, client)}
        _ -> {state.client, state}
      end
    else
      {state.client, state}
    end
  end

  # Best-effort teardown of a dedicated game connection, so a failed pass
  # does not leak a half-open socket until Timeline restarts.

  defp stop_game_client(state, field) do
    case Map.get(state, field) do
      pid when is_pid(pid) ->
        Client.stop(pid)
        Map.put(state, field, nil)

      _ ->
        state
    end
  catch
    _, _ -> Map.put(state, field, nil)
  end

  # The tail dropped: clear it and arm the reopen that recovery runs on.
  defp drop_latest(state) do
    state |> Map.put(:latest_ref, nil) |> schedule_latest_retry(1)
  end

  # A live type stream: keep the tail open so later items arrive without
  # a re-open, and bound the snapshot to `gt` when there is a cursor.
  # With no cursor the first pass carries the whole backlog — the one
  # time the store is walked — and every pass after it carries only what
  # arrived since. `old` stays true so a restart still catches up on the
  # window it missed; the cursor is what keeps that catch-up small.
  defp live_by_type(type, cursor) do
    base = %{"type" => type, "live" => true, "old" => true}
    [if(cursor, do: Map.put(base, "gt", cursor), else: base)]
  end

  defp drain_due?(%{last_drain_at: nil}), do: true

  defp drain_due?(%{last_drain_at: at}) do
    System.monotonic_time(:millisecond) - at > @drain_refresh_ms
  end

  # A profile page rides a connection of its own, for the reason the
  # contact drain has one: the rows are ordered frames behind every
  # stream the heartbeat's reload opens, and on the shared connection
  # that queue is what the page waits out — measured here at five to
  # nine seconds to first row during a reload, against ~160ms when the
  # connection is quiet. One SHS dial buys the page its own lane, and
  # it is paid once: the connection is kept for the pages after it.
  #
  # A dial that fails falls back to the shared client — correct, just
  # with the starvation caveat — and tests (drain_connection: false)
  # never dial at all, answering from the fake client directly.
  defp pages_endpoint(state) do
    cond do
      is_pid(state.pages_client) and Process.alive?(state.pages_client) ->
        {state.pages_client, state}

      Keyword.get(Sidecar.config(), :drain_connection, true) == false ->
        {state.client, state}

      not is_pid(state.client) ->
        {nil, state}

      true ->
        dial_pages(state)
    end
  end

  defp dial_pages(state) do
    secret = Path.join(HighWire.ssb_dir(), "secret")

    if File.exists?(secret) do
      case start_client(secret) do
        {:ok, client} -> {client, %{state | pages_client: client}}
        _ -> {state.client, state}
      end
    else
      {state.client, state}
    end
  end

  # An already-open dedicated connection wins; tests (drain_connection:
  # false) and a failed dial fall back to the main client — correct in
  # both cases: the fake client answers stream calls directly, and the
  # main client still works, just with the starvation caveat.
  defp drain_endpoint(state) do
    cond do
      is_pid(state.drain_client) and Process.alive?(state.drain_client) ->
        {state.drain_client, state}

      Keyword.get(Sidecar.config(), :drain_connection, true) == false ->
        {state.client, state}

      not is_pid(state.client) ->
        {nil, state}

      true ->
        dial_drain(state)
    end
  end

  defp dial_drain(state) do
    secret = Path.join(HighWire.ssb_dir(), "secret")

    if File.exists?(secret) do
      case start_client(secret) do
        {:ok, client} -> {client, %{state | drain_client: client}}
        _ -> {state.client, state}
      end
    else
      {state.client, state}
    end
  end

  # Best-effort teardown of the dedicated drain connection — a failed
  # pass must not leak a half-open socket until Timeline restarts.
  defp stop_drain_client(%{drain_client: pid} = state) when is_pid(pid) do
    Client.stop(pid)
    clear_contact_pass(%{state | drain_client: nil})
  catch
    _, _ -> %{state | drain_client: nil}
  end

  defp stop_drain_client(state), do: state

  defp open_feeds(state) do
    max = Keyword.get(Sidecar.config(), :max_feeds, 400)
    per = Keyword.get(Sidecar.config(), :messages_per_feed, 10)

    # Own feed first, then alphabetical; the take(max) below can never
    # drop the account's own messages off the timeline.
    ids =
      case state.self_id do
        nil ->
          Enum.sort(state.follows)

        self ->
          [self | state.follows |> Enum.reject(&(&1 == self)) |> Enum.sort()]
      end
      |> Enum.take(max)

    ids
    |> Map.new(fn fid ->
      {:ok, ref} =
        Client.stream(
          state.client,
          ["createHistoryStream"],
          [%{"id" => fid, "limit" => per, "reverse" => true}],
          self()
        )

      {ref, fid}
    end)
  end

  # Refs of pages whose streams outlived their answer — a page that
  # timed out, or one that filled while the engine kept offering rows.
  # Read through a helper because handlers also run against hand-built
  # state in tests, which may not carry the field; the running process
  # always does.
  defp abandoned(state), do: Map.get(state, :abandoned, MapSet.new())

  defp remember_abandoned(state, ref) do
    Map.put(state, :abandoned, MapSet.put(abandoned(state), ref))
  end

  defp forget_abandoned(state, ref) do
    Map.put(state, :abandoned, MapSet.delete(abandoned(state), ref))
  end

  # One line per dropped connection, not one per stream that rode it: the
  # window opens a stream per followed feed, so one socket close otherwise
  # writes hundreds of lines that say the same thing. The window and the
  # drain tails use separate connections, so each keeps its own stamp in
  # `key`, and a reason that is not a connection drop keeps its own line.
  defp log_stream_error(state, key, where, reason) when reason in [:closed, :peer_closed] do
    now = System.monotonic_time(:millisecond)
    at = Map.get(state, key)

    if is_integer(at) and now - at < @drop_log_ms do
      state
    else
      Logger.debug("timeline: #{where} connection closed; its streams ended")
      Map.put(state, key, now)
    end
  end

  defp log_stream_error(state, _key, where, reason) do
    Logger.debug("timeline: #{where} stream failed: #{inspect(reason)}")
    state
  end

  defp feed_done(state, ref, _result) do
    case Map.pop(state.pending, ref) do
      {nil, _} ->
        {:noreply, state}

      {_feed, pending} ->
        state = %{state | pending: pending, done_count: state.done_count + 1}

        cond do
          map_size(pending) == 0 ->
            {:noreply, finalize(state)}

          # First load only: paint once a sliver of the window is in,
          # rather than waiting on all 400 streams. The final payload
          # replaces this one wholesale.
          state.status != :ok and state.done_count == @first_paint_feeds ->
            {:noreply, broadcast_preliminary(state)}

          true ->
            {:noreply, state}
        end
    end
  end

  # acc survives finalize: the contact drain can land after the feed
  # payload is already final, and the rebuild needs the window that
  # built it. The next reload resets acc anyway.
  defp finalize(state) do
    # A reply whose parent aged out of the window has its conversation
    # elsewhere: fetch the missing head into the window before the fold,
    # so the reply seats under a row that shows the post it answers and
    # the tab's loaded thread and the window row are one row, not two.
    state = adopt_missing(state)

    # Fold the thread graph before the rows: a reply whose parent has aged
    # out of the window still lands in its conversation instead of heading
    # a row of its own.
    previous = thread_roots(state)
    previous_parents = thread_parents(state)
    roots = fold_thread_roots(state.acc, previous)
    parents = fold_thread_parents(state.acc, previous_parents)
    persist_thread_roots(previous, roots, previous_parents, parents)
    state = state |> Map.put(:thread_roots, roots) |> Map.put(:thread_parents, parents)

    {payload, missing, base, post_refs} = build_payload(state)

    # The reload heartbeat re-fetches the window and lands here every time.
    # A rebuild that produced the same payload as the last one is not
    # news: skip the broadcast and the profile writes, so a quiet feed
    # stays quiet. The comparison is structural — the same window, the
    # same store facts, the same rows.
    state =
      if payload == state.messages do
        state
      else
        broadcast_updated(payload)
        %{state | messages: payload}
      end

    state = cache_payload(state, payload)
    state = %{state | status: :ok, pending: %{}, done_count: 0}
    kick_profile_fetch(state, missing, base, post_refs)
  end

  # Restore the last first screen for the rail. Contacts get their old
  # candidate list and draw so the engine's matching list keeps them;
  # suggestions come from Suggester's cache, their only disk copy, and
  # are filtered like live rows. The stored rows become the state's last
  # read, so later diffs compare like with like.
  defp seed_cached_screen(state) do
    case cached_messages() do
      nil ->
        state

      payload ->
        follows = Map.get(payload, :follows, [])
        blocked = Map.get(payload, :blocked, [])
        self_id = Map.get(payload, :self_id)

        Contacts.seed(
          Enum.reject(follows, &(&1 == self_id)),
          Map.get(payload, :contacts, [])
        )

        suggestions = reject_covered(state.suggestions, follows, blocked)

        # The saved screen carries the revision its avatars were drawn
        # at. A file written before that key was kept carries none, and
        # the broadcasts built from these messages read one, so it is
        # filled in here. The counter starts at it, so the first bump of
        # the session is newer than every avatar already drawn.
        rev = Map.get(payload, :blob_rev, 0)

        %{
          state
          | messages: payload |> Map.put(:suggestions, suggestions) |> Map.put(:blob_rev, rev),
            suggestions: suggestions,
            blob_rev: rev
        }
    end
  end

  # The feed the last session closed on, when it was this identity's:
  # another account's rows are not this reader's page, and the window's
  # first payload replaces whatever is shown here anyway.
  defp cached_messages do
    case TimelineCache.load() do
      %{self_id: nil} = payload ->
        payload

      %{self_id: id} = payload when is_binary(id) ->
        if id == Identities.active_id(), do: payload

      _ ->
        nil
    end
  end

  # Keep the first screen of the payload this session last completed,
  # so the next one opens with rows instead of an empty page. A rebuild
  # writes at most once every @cache_interval_ms: the next restart can
  # only show the last write anyway.
  defp cache_payload(state, payload) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state, :payload_cached_at) do
      nil ->
        TimelineCache.save(payload)
        Map.put(state, :payload_cached_at, now)

      at when now - at >= @cache_interval_ms ->
        TimelineCache.save(payload)
        Map.put(state, :payload_cached_at, now)

      _at ->
        state
    end
  end

  # The contact drain finished: fold the follow events into the
  # store-wide list. If the feed payload is already final, rebuild so
  # the rows show now instead of on the next reload; when feeds are
  # still streaming, their own finalize pass picks the messages up.
  defp contact_drained(state) do
    state = fold_contact_batch(state)
    fresh? = Map.get(state, :contact_fresh?, false)

    state =
      %{
        state
        | contact_ref: nil,
          contact_buf: [],
          last_drain_at: System.monotonic_time(:millisecond)
      }
      |> clear_contact_pass()

    # A refilled store-wide contact graph is a new ranking input. Hand it
    # to the Suggester off-process; Timeline never ranks inline.
    cast_contacts(state)

    if fresh? and state.status == :ok and map_size(state.pending) == 0 do
      {:noreply, finalize(state)}
    else
      {:noreply, state}
    end
  end

  # Merge whatever the pass has buffered. A message already in
  # `contact_keys` is a repeat — the same edit redelivered, or our own
  # publish folded at the moment it went out — and contributes nothing.
  defp fold_contact_batch(%{contact_buf: []} = state), do: state

  defp fold_contact_batch(state) do
    buffer = state.contact_buf

    fresh =
      buffer
      |> Enum.reverse()
      |> Enum.reject(&MapSet.member?(state.contact_keys, &1["key"]))

    # The pass reads every contact message in the store, so the newest
    # state of each follow or block is folded here once — this is the
    # graph a profile shows for the feed it is about.
    Enum.each(fresh, &Relations.fold/1)

    edges = fold_edges(state.contact_edges, fresh)
    collapsed = fold_contacts(state.collapsed_contacts, fresh)

    # What this batch moved is kept as it folds: the keys are what let
    # the cursor be approximate, the new edges are the ranking's input
    # next session, and only the directions the batch touched are
    # rewritten. A boot then starts where this one left off instead of
    # walking and folding the whole table again.
    # Keys before the cursor: the cursor is what makes a message
    # undeliverable again, so it moves only once what it skips is
    # recorded.
    ContactCache.put_keys(Enum.map(fresh, & &1["key"]))
    ContactCache.put_edges(MapSet.to_list(MapSet.difference(edges, state.contact_edges)))
    ContactCache.put_groups(touched_groups(fresh, collapsed))
    advance_cursor("contact", buffer)

    state = %{
      state
      | contact_buf: [],
        contact_keys: Enum.reduce(fresh, state.contact_keys, &MapSet.put(&2, &1["key"])),
        contact_edges: edges,
        collapsed_contacts: collapsed
    }

    Map.put(state, :contact_fresh?, Map.get(state, :contact_fresh?, false) or fresh != [])
  end

  # The directions a batch re-folded, with the spates they now hold.
  # Grouping is what `fold_contacts/2` did with the same messages, so
  # every group here has a row to write.
  defp touched_groups(fresh, collapsed) do
    fresh
    |> group_contacts()
    |> Map.keys()
    |> Enum.flat_map(fn group ->
      case Map.fetch(collapsed.rows, group) do
        {:ok, spates} -> [{group, spates}]
        :error -> []
      end
    end)
  end

  # A pass's "anything folded" marker, written through Map.put so a
  # hand-built state (tests, older shapes) without the key still works.
  defp clear_contact_pass(state), do: Map.put(state, :contact_fresh?, false)

  # The about pass completed — a tighter rail filter is a new ranking
  # input. Entries only grow, like Profile's read model and the contact
  # list: one pass answers until the next cycle's, and a feed whose
  # about arrives later joins the set on the pass that sees it.
  defp about_drained(state) do
    cast_contacts(state)

    {:noreply, refresh_names(state)}
  end

  # Fold one about into the rail's id set and, when its author is the
  # feed itself or us, its name, bio and picture into the read model —
  # the feed's word and ours into their separate slots, so ours stands
  # over the feed's later words. Returns whether display fields were
  # written, so a live tail can republish just when something changed.
  defp fold_about(state, msg) do
    case about_fields(msg) do
      nil ->
        {state, false}

      {id, author, fields} ->
        known = state.about_ids || MapSet.new()

        # A new id is written through to the profile file with the names:
        # the rail's filter must be armed from disk on the next boot, or
        # the drain's cursor would leave suggestions with nothing to rank.
        state =
          if MapSet.member?(known, id) do
            state
          else
            Profile.put_about_id(id)
            %{state | about_ids: MapSet.put(known, id)}
          end

        source = about_source(author, id, state.self_id)

        if source != nil and map_size(fields) > 0 do
          Profile.put_about(id, fields, source)
          {state, true}
        else
          {state, false}
        end
    end
  end

  # Names are applied to the payload from the read model when it is built,
  # and the about stream can teach the model a name the current payload
  # does not carry. Republish it (nothing else moves) so the rail, rows
  # and composer catch up without waiting for unrelated traffic.
  defp refresh_names(%{status: :ok, messages: %{profiles: profiles, blob_rev: _}} = state)
       when is_map(profiles) do
    named = Profile.with_names(profiles)

    if named == profiles do
      state
    else
      payload = %{state.messages | profiles: named}
      broadcast_updated(payload)
      %{state | messages: payload}
    end
  end

  defp refresh_names(state), do: state

  # A tombstone pass — the snapshot's close sentinel or the finite
  # fallback's `:done`. Each delete names the message it asks readers to
  # drop; the index keeps that key with the deleter's id, and the render
  # path honours it only when the deleter is the author. A completed pass
  # re-renders, so a message that just became tombstoned leaves the feed
  # without waiting for the next cycle. The ref is not cleared: the live
  # tail stays open, and later items fold through this same path.
  defp tombstone_drained(state) do
    entries = state.tombstone_buf |> Enum.flat_map(&List.wrap(MessageIndex.tombstone(&1)))
    if entries != [], do: MessageIndex.record_deletes(entries)
    advance_cursor("delete", state.tombstone_buf)

    state = %{state | tombstone_buf: []}

    if entries != [] and state.status == :ok and map_size(state.pending) == 0 do
      {:noreply, finalize(state)}
    else
      {:noreply, state}
    end
  end

  # An edit pass — the snapshot's close sentinel or the finite fallback's
  # `:done`. Each edit names the post it revises; the index keeps the
  # target's thread root so an edit threads under a post that has aged out
  # of the window. Roots resolve against the window in hand — the target's
  # own root pointer when it is here, the target itself when it heads its
  # own conversation, and the index's last answer when the target is not
  # in view at all. The ref is not cleared: the live tail stays open.
  defp edit_drained(state) do
    by_key = Map.new(state.acc, fn msg -> {msg["key"], msg} end)

    entries =
      for msg <- state.edit_buf, {edit_key, target} <- List.wrap(MessageIndex.edit(msg)) do
        {edit_key, target,
         edit_root(target, by_key, thread_roots(state)) || MessageIndex.edit_thread_root(target)}
      end

    if entries != [], do: MessageIndex.record_edits(entries)
    advance_cursor("post-edit", state.edit_buf)

    state = %{state | edit_buf: []}

    if entries != [] and state.status == :ok and map_size(state.pending) == 0 do
      {:noreply, finalize(state)}
    else
      {:noreply, state}
    end
  end

  # The cursor is the highest received time among the items just folded —
  # the envelope's top-level `timestamp`, the same field the engine's `gt`
  # compares against. An item with no usable time leaves the cursor alone.
  defp advance_cursor(_type, []), do: :ok

  defp advance_cursor(type, msgs) do
    case msgs |> Enum.map(&received_ts/1) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end) do
      nil -> :ok
      ts -> MessageIndex.advance_cursor(type, ts)
    end
  end

  defp received_ts(%{"timestamp" => ts}) when is_integer(ts), do: ts
  defp received_ts(_), do: nil

  defp edit_root(target, by_key, roots) do
    case Map.get(by_key, target) do
      nil -> nil
      parent -> thread_root(parent, by_key, roots) || target
    end
  end

  # The feed an about message speaks for: the `about` field when it
  # names a feed. The target is what counts — the store can name a feed
  # when something says about *it*; a feed whose abouts only speak for
  # others still renders as a bare id.
  # The display fields an about message carries for its target: the name
  # and the bio, the picture, and the author who wrote them. A name is
  # only the feed's own word for itself, or ours about them — anyone can
  # publish an about naming someone, and a third party's "documentary"
  # for a target is not what that target goes by. An about carrying
  # none of the three is still a fact about the id (the store can speak
  # for it) but nothing to write.
  defp about_fields(msg) do
    case content(msg) do
      %{"type" => "about", "about" => <<"@", _::binary>> = about} ->
        {about, author_id(msg), Map.take(content(msg), ["name", "description", "image"])}

      _ ->
        nil
    end
  end

  defp author_id(msg) do
    case msg do
      %{"value" => %{"author" => author}} when is_binary(author) -> author
      _ -> nil
    end
  end

  # Whose word an about carries: the feed's own when author and target
  # are one, ours when the author is the identity using this store —
  # and nothing at all from anyone else. Anyone can publish an about
  # naming another feed, so a third party's name is not what that
  # target wears; ours is ours, kept in its own slot so it holds over
  # the feed's later names and can be taken back.
  defp about_source(author, target, self_id) do
    cond do
      is_binary(author) and author == target -> :own
      is_binary(author) and author == self_id -> :ours
      true -> nil
    end
  end

  # First-paint snapshot: same payload, nothing cleared — feeds are
  # still streaming and the final pass rebuilds it wholesale.
  defp broadcast_preliminary(state) do
    {payload, _missing, _base, _refs} = build_payload(state)

    broadcast_updated(payload)

    %{state | status: :ok, messages: payload}
  end

  defp build_payload(state) do
    # The window (acc) plus the store-wide contact drain: follow events
    # are rare and old, so they routinely sit outside the per-feed window
    # and would otherwise age out of every payload. The drain arrives as
    # one edit per relationship, so only the spate anchors — the edits the
    # rows actually render — merge in; the folded rows carry the rest.
    #
    # The drain reads the whole store, which includes everyone the account
    # does not follow. Those rows are not this timeline's business and
    # there are enough of them to fill the 2000-row cap on their own —
    # strangers' follow spates would push the reader's actual feed off the
    # bottom. Only followed authors (and the account itself) keep rows.
    visible = MapSet.new(state.follows) |> MapSet.put(state.self_id)

    contacts =
      state.collapsed_contacts.rows
      |> Map.values()
      |> List.flatten()
      |> Enum.filter(&MapSet.member?(visible, &1.author))

    anchors = Enum.map(contacts, &row_msg/1)
    acc = Enum.uniq_by(state.acc ++ anchors, & &1["key"])

    likes = likes_state(acc)
    like_counts = like_counts(likes)

    roots = thread_roots(state)

    # Flat list (order-of-arrival view). The LiveView's search reads only
    # author, text, type/root/fork, key (for rootless posts) and the
    # thread head the fold resolved, so each message is projected down to
    # those before it leaves the payload — the full value/signature/hash
    # bloat was pure bytes on first paint. Same newest-first ordering,
    # same generous cap for infinite scroll.
    messages =
      acc
      |> Enum.sort_by(&bump_ts/1, :desc)
      |> Enum.take(2000)
      |> Enum.map(&search_projection(&1, roots))

    feed = build_feed(acc, state.self_id, like_counts, contacts, roots)

    # key → author, but only for the keys the rows about to go out can
    # ask about: each row's own message, its previewed replies, and the
    # targets its sentences name (`about`, `link`, `revisionRoot` and
    # friends). Building it over the whole pass instead shipped a
    # store-sized map — 228k entries and ~90% of the payload — to every
    # view on every mount and reload, to answer lookups the window never
    # makes. The map is now bounded by what is on screen.
    index = author_index(acc, feed, messages)

    # Suggestion rows need names/avatars too, or the sidebar shows bare
    # short ids for strangers — profile fetch covers them on top of the
    # usual participants + follows.
    suggestions =
      state |> Map.get(:suggestions, []) |> reject_covered(state.follows, blocked_ids(state))

    sugg_ids = for s <- suggestions, is_binary(s["id"]), do: s["id"]

    # Parked ensure_profiles ids ride along, so every finalize also
    # retries whatever the window never asked for and the fetch missed.
    wants = state |> Map.get(:profile_wants, MapSet.new()) |> MapSet.to_list()

    ids = Enum.uniq(profile_ids(feed, state.follows) ++ sugg_ids ++ wants)
    known = Map.get(state.messages, :profiles, %{})
    missing = Enum.reject(ids, &Map.has_key?(known, &1))
    # The engine's name for a feed may be someone else's label for it; the
    # payload carries images, and the read model supplies the names.
    #
    # The read model is also on disk: seed the payload from it before the
    # engine answers anything, so the first paint carries the names and
    # pictures the last session resolved instead of short ids and tiles.
    # The engine's answer for an id stands over the seed even when its
    # image is nil, so a removed picture is not put back.
    base =
      ids
      |> Profile.payload_profiles()
      |> Map.merge(Map.take(known, ids))
      |> Profile.with_names()

    post_refs = post_blob_refs(acc)

    payload = %{
      feed: feed,
      messages: messages,
      like_counts: like_counts,
      likes_by: like_authors(likes),
      my_likes: my_likes(likes, state.self_id),
      index: index,
      follows: state.follows,
      blocked: blocked_ids(state),
      self_id: state.self_id,
      profiles: base,
      blob_rev: state.blob_rev,
      suggestions: suggestions,
      contacts: Contacts.get_contacts()
    }

    {payload, missing, base, post_refs}
  end

  # Names and blob wants run after the payload is out: the feed must not
  # wait on hundreds of avatar round trips. One worker at a time — a
  # finalize while it runs skips, and the pass after it finishes rechecks
  # whatever is still missing. The worker also carries the blob wants, so
  # a finalize whose profiles are ALL known must still run it when the
  # window holds unseen images: blobs from fresh posts by known authors
  # are exactly when the wants matter, and skipping on an empty missing
  # list is what left those bytes never filling in.
  defp kick_profile_fetch(%{profile_fetching?: true} = state, _missing, _base, _refs),
    do: state

  defp kick_profile_fetch(state, missing, base, post_refs) do
    if missing == [] and post_refs == [] and Enum.all?(image_refs(base), &is_nil/1) do
      state
    else
      spawn_profile_worker(state, missing, base, post_refs)
    end
  end

  defp spawn_profile_worker(state, missing, _base, post_refs) do
    if is_pid(state.client) and Process.alive?(state.client) do
      client = state.client
      parent = self()

      spawn(fn ->
        try do
          t0 = System.monotonic_time(:millisecond)
          fetched = fetch_profiles(client, missing)
          took = System.monotonic_time(:millisecond) - t0

          # Hand the names and avatars over before asking any peer for
          # bytes. A want waits on the peer, so publishing behind the
          # want loop kept a whole window reading as short ids and color
          # tiles long after its profiles had already arrived.
          send(parent, {:profiles_fetched, fetched})
          Logger.debug("timeline: #{map_size(fetched)} profiles in #{took}ms")

          want_missing_blobs(client, post_refs ++ image_refs(fetched))
        catch
          kind, reason ->
            Logger.debug("timeline: profile worker failed: #{inspect({kind, reason})}")
            send(parent, {:profiles_fetched, %{}})
        end
      end)

      %{state | profile_fetching?: true}
    else
      state
    end
  end

  # An ensure_profiles arrived: fetch now if a worker is idle. When one
  # is already running it is not interrupted — build_payload unions the
  # wants into its missing list, so the pass after it finishes retries
  # whatever the wants still hold.
  defp kick_wanted_profiles(%{profile_fetching?: true} = state), do: state

  defp kick_wanted_profiles(state) do
    # A want parked on a dead connection would wait for a reconnect nothing
    # had asked for: the page would show a short id for a name this node can
    # read the moment there is a connection to ask. Rebuild it here, and let
    # the wants ride the next pass.
    client = Map.get(state, :client)

    if is_pid(client) and not Process.alive?(client) do
      Logger.debug("timeline: profile want on a dead connection, reconnecting")
      reset_connection(state)
    else
      known = state |> Map.get(:messages, %{}) |> Map.get(:profiles, %{})

      wanted =
        state
        |> Map.get(:profile_wants, MapSet.new())
        |> MapSet.to_list()
        |> Enum.reject(&Map.has_key?(known, &1))

      kick_profile_fetch(state, wanted, Map.take(known, wanted), [])
    end
  end

  # -- profiles -----------------------------------------------------------

  # Feeds whose name/avatar the UI can show: every thread participant
  # plus the follow list (sidebar), capped so a huge graph cannot turn
  # one finalize into thousands of round trips.
  defp profile_ids(feed, follows) do
    (Enum.flat_map(feed, & &1.participants) ++ follows)
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "@")))
    |> Enum.uniq()
    |> Enum.take(600)
  end

  # Concurrent across ids: the muxrpc client pipelines in-flight requests
  # over one connection, so 8-wide turns a serial crawl into a couple of
  # round-trip groups. A dead client or a timeout drops that id only.
  defp fetch_profiles(client, ids) do
    ids
    |> Task.async_stream(
      fn id ->
        case avatar_of(client, id) do
          {:ok, profile} -> {id, profile}
          _other -> nil
        end
      end,
      max_concurrency: 8,
      ordered: false,
      timeout: 5_000,
      on_timeout: :kill_task
    )
    |> Enum.reduce(%{}, fn
      {:ok, {id, profile}}, acc when not is_nil(profile) -> Map.put(acc, id, profile)
      {:ok, nil}, acc -> acc
      {:exit, _reason}, acc -> acc
    end)
  end

  # One patchwork.profile.avatar call per feed; a dead client stops the
  # pass (keep what came back), a timeout just skips that feed.
  defp avatar_of(nil, _id), do: :stop

  defp avatar_of(client, id) do
    case Client.call(client, ["patchwork", "profile", "avatar"], [%{"id" => id}], 1_500) do
      {:ok, %{"name" => name, "image" => image}} ->
        {:ok, %{name: label(name), image: image_ref(image)}}

      _ ->
        :error
    end
  catch
    _kind, _reason -> if is_pid(client) and Process.alive?(client), do: :error, else: :stop
  end

  # Avatars, post images and linked blobs we have never seen: register
  # wants so the sidecar pulls them from the gossip graph; /blob/ serves
  # a neutral missing-blob placeholder until the bytes land (the
  # blobs.ls tail then bumps blob_rev and the UI refreshes).
  #
  # The engine holds a want durably (`blob_want`) and re-advertises it,
  # so a ref only needs wanting once: this pass asks for the newly
  # fetched avatars and this window's images, not every known profile's
  # again. Kept small and quick because a peer that cannot answer costs
  # the full timeout per ref.
  defp want_missing_blobs(client, refs) do
    refs
    |> Enum.filter(&(is_binary(&1) and not Blob.local?(&1)))
    |> Enum.uniq()
    |> Enum.take(40)
    |> Enum.each(fn ref ->
      try do
        _ = Client.call(client, ["blobs", "want"], [ref], 300)
        :ok
      catch
        _, _ -> :ok
      end
    end)
  end

  defp image_refs(profiles) do
    Enum.map(profiles, fn {_id, p} -> p[:image] end)
  end

  # Blob refs in post bodies — image targets, file links and bare refs —
  # all ride as wants, so a link to a blob outside the local store asks
  # peers for it instead of staying a missing link.
  defp post_blob_refs(acc) do
    acc
    |> Enum.filter(&post?/1)
    |> Enum.map(fn msg -> content(msg)["text"] end)
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&Blob.refs_in/1)
    |> Enum.uniq()
  end

  defp label(v) when is_binary(v) and v != "", do: v
  defp label(_), do: nil

  defp image_ref(%{"link" => link}) when is_binary(link), do: link
  defp image_ref(v) when is_binary(v), do: v
  defp image_ref(_), do: nil

  # Patchwork/Poncho Wonky publicFeed.roots semantics: one row per thread
  # positioned at its latest bumping activity; votes never row/bump;
  # rootless posts are their own rows; contact messages collapse into one
  # row per author per direction per spate listing who they touched.
  @doc false
  def build_feed(acc, self_id, like_counts) do
    build_feed(acc, self_id, like_counts, nil, %{})
  end

  # The payload path hands the fold's graph in as well: a window that no
  # longer holds a message's parents answers their chain from there.
  @doc false
  def build_feed(acc, self_id, like_counts, roots) when is_map(roots) do
    build_feed(acc, self_id, like_counts, nil, roots)
  end

  defp build_feed(acc, self_id, like_counts, contact_entries, roots) do
    # Every row builder below names a message by its value map
    # (value["author"], value["content"], …), so a record whose envelope
    # carries no value map — a corrupt one — would crash the timeline
    # process, and because the supervisor restarts it into the same
    # store window, crash it again on the next reload. Drop those once,
    # here, rather than guarding each reader; a message with nothing in
    # its value has nothing to render anyway.
    acc = Enum.filter(acc, &value_of/1)
    acc = Enum.map(acc, &sanitize_text/1)

    # A caller that already folded the store-wide contact drain (the
    # payload path) hands the finished rows in; the raw path folds them
    # here, once, off the sanitized window.
    contact_entries =
      case contact_entries do
        nil -> collapse_contacts(acc) |> Map.values() |> List.flatten()
        entries -> entries
      end

    # Boxed (encrypted) messages never form public rows — the Private tab
    # shows them decrypted, straight from privateFeed.
    acc = Enum.reject(acc, &boxed?/1)

    # A message its own author has tombstoned is gone: it leaves the feed
    # the same way a boxed message never joins it. The index holds the
    # deleter's id, so a delete from anyone else is ignored here.
    acc = Enum.reject(acc, &tombstoned?/1)

    # Games own their rows. A move is not a post, and a game's messages are
    # threaded on the challenge key, so leaving them in would either thread a
    # board under a challenge or collapse a session into "sent a … message".
    # The gameroom reads them from the store instead — including the chess
    # the network already carries in its older format, which the legacy
    # drain files the same way and which used to leave a bare row here for
    # every move, in a feed it no longer belongs to.
    acc = Enum.reject(acc, &game_message?/1)

    by_key = Map.new(acc, fn msg -> {msg["key"], msg} end)
    # An edit revises the post named by revisionRoot/revisionBranch/root.
    # It threads under that post instead of standing alone, so the row it
    # lands on carries the newest text rather than a bare "edited a post"
    # line pointing nowhere. `edited_by` records the revisions of the
    # row's head; a reply's revisions belong to the reply itself.
    edit_index = edit_index(acc)
    {_contacts, rest} = Enum.split_with(acc, &contact?/1)

    # The fold already resolved every window message's root into the
    # graph — read that answer instead of walking the same chain again,
    # so a message's root is computed once per pass. The fallback covers a
    # caller that brought no graph (build_feed/3) and the messages the
    # fold does not file: an edit threads under the post it revises.
    {groups, standalone} =
      Enum.reduce(rest, {%{}, []}, fn msg, {groups, alone} ->
        case folded_root(msg, by_key, roots, edit_index) do
          nil -> {groups, [msg | alone]}
          root -> {Map.update(groups, root, [msg], &[msg | &1]), alone}
        end
      end)

    thread_entries =
      groups
      |> Enum.map(fn {root_key, group} ->
        build_thread_entry(root_key, group, by_key, like_counts, self_id)
      end)

    standalone = Enum.reverse(standalone)

    contact_entries = Enum.map(contact_entries, &contact_row(&1, self_id))

    other_entries =
      standalone
      |> Enum.reject(&vote?/1)
      |> Enum.split_with(&post?/1)
      |> then(fn {posts, events} ->
        {unknown, labelled} = Enum.split_with(events, &unknown_type?/1)

        post_entries =
          Enum.map(posts, fn msg ->
            build_entry(
              :post,
              msg,
              bump_ts(msg),
              [msg["value"]["author"]],
              0,
              Map.get(like_counts, msg["key"] || "", 0),
              [],
              self_id: self_id,
              rooted: true,
              mentioned?: mentions_self?(msg, self_id)
            )
          end)

        {channels, labelled} = Enum.split_with(labelled, &channel?/1)

        labelled_entries = Enum.map(labelled, &event_row(&1, like_counts, self_id))

        channel_entries =
          channels
          |> collapse_channels()
          |> Enum.map(&channel_entry(&1, self_id))

        event_entries =
          unknown
          |> collapse_events()
          |> Enum.map(&event_entry(&1, like_counts, self_id))

        post_entries ++ labelled_entries ++ channel_entries ++ event_entries
      end)

    (thread_entries ++ contact_entries ++ other_entries)
    |> Enum.sort_by(& &1.activity, :desc)
    |> Enum.take(2000)
  end

  # One row per thread: the head's newest text, the reply rollup, the
  # likes, a preview of the most recent replies, and the activity that
  # positions the row. `edited_by` names the head's own revisers — the
  # note beside the row marks the text the reader sees as a revision.
  defp build_thread_entry(root_key, group, by_key, like_counts, self_id) do
    root_msg = Map.get(by_key, root_key)

    sorted = Enum.sort_by(group, &bump_ts/1, :desc)

    # The revisions the group absorbed, newest first under the post
    # each revises. A revision belongs to its post, not to the thread
    # at large: the root's revisions are the row's own text, and a
    # reply's revisions belong to that reply.
    revised =
      sorted
      |> Enum.filter(&edit?/1)
      |> Enum.group_by(&edit_target_key/1)

    head_edits = Map.get(revised, root_key, [])

    # A row's text is the newest revision of the post it shows —
    # otherwise the feed renders the pre-edit body forever and the
    # edit is a row the reader can't act on. A reply's revision never
    # takes the head's place: the row keeps the root's text.
    row_msg =
      case head_edits do
        [latest | _] -> latest
        [] -> root_msg || hd(sorted)
      end

    # Each reply speaks once, at its newest wording: where a revision
    # absorbed a reply, the revision stands in and the pre-edit
    # original drops out — the same reply at an older wording is not a
    # second reply, and it never greets its own row with the body the
    # edit just replaced. A fallback head (root absent from the
    # window) is excluded too, else it greets its own row.
    fresh =
      sorted
      |> Enum.filter(&post?/1)
      |> Enum.reject(
        &(&1["key"] in [root_key, row_msg["key"]] or Map.has_key?(revised, &1["key"]))
      )
      |> Enum.concat(
        revised
        |> Enum.reject(fn {target, _} -> target == root_key end)
        |> Enum.map(fn {_target, [latest | _]} -> latest end)
      )
      |> Enum.sort_by(&bump_ts/1, :desc)

    recent =
      fresh
      |> Enum.take(3)
      |> Enum.map(&with_reply_to(&1, root_key))

    replies = reply_count(fresh)

    likes = thread_likes(group, root_key, like_counts)

    # The edit is activity on the post: a revision moves the row up
    # the feed exactly like a reply does.
    activity = sorted |> Enum.map(&bump_ts/1) |> Enum.max()

    participants = thread_participants(group, root_msg)

    # A mention anywhere in the thread marks the row — including the
    # root when it never made it into the window, which is exactly
    # where keying off content["root"] alone loses mentions.
    mentioned? = Enum.any?(maybe_cons(root_msg, group), &mentions_self?(&1, self_id))

    build_entry(:thread, row_msg, activity, participants, replies, likes, recent,
      self_id: self_id,
      rooted: root_msg != nil,
      mentioned?: mentioned?,
      root_key: root_key
    )
    |> Map.put(:edited_by, Enum.map(head_edits, & &1["value"]["author"]))
  end

  # Contact edits arrive as many messages per author; they collapse into
  # one row per author *per direction* *per spate* — who they followed,
  # who they blocked, who they let go — positioned at the latest edit of
  # that spate. The direction is the row's key, not a detail: a block
  # shown as a follow would invert the reader's picture of the graph.
  #
  # A spate is one session of edits; the cooloff opens the next line, so
  # history keeps its own rows instead of being re-counted at the top.
  # The store-wide drain hands every payload every contact edit the
  # store holds, and folding all of them into a single row pasted the
  # author's whole graph beside a block made this year: "blocked … +199
  # more".
  # The rail ranks against the follows the store holds. `Suggest` wants
  # them as contact messages, but the graph it builds keeps only the
  # positive edges and discards duplicates — so one message per
  # relationship says the same thing as the store's whole history at a
  # fraction of the memory, and it is the same list every cast, which is
  # what lets the Suggester recognise unchanged inputs.
  defp cast_contacts(state) do
    edges = Map.get(state, :contact_edges, MapSet.new())

    if MapSet.size(edges) > 0 do
      Suggester.cast_inputs(
        edge_msgs(edges),
        state.follows,
        state.self_id,
        state.about_ids,
        state.blocked
      )
    end
  end

  defp edge_msgs(edges) do
    edges
    |> Enum.sort()
    |> Enum.map(fn {from, to} ->
      %{
        "value" => %{
          "author" => from,
          "content" => %{"type" => "contact", "contact" => to, "following" => true}
        }
      }
    end)
  end

  # Only a positive follow is an edge: an unfollow or a block never
  # endorses, and `Suggest` reads nothing else from the message.
  defp fold_edges(edges, msgs) do
    Enum.reduce(msgs, edges, fn msg, acc ->
      value = value_of(msg) || %{}
      c = content(msg)

      with true <- c["following"] == true,
           from when is_binary(from) <- value["author"],
           to when is_binary(to) <- c["contact"],
           true <- FeedId.valid?(to) do
        MapSet.put(acc, {from, to})
      else
        _ -> acc
      end
    end)
  end

  # Fold a fresh batch of contact edits into the stored collapse. Only
  # the directions the batch touched are re-split; every other direction
  # keeps the rows it already had, so a store-wide drain folds each
  # direction once and a later edit folds its own direction alone rather
  # than re-reading the whole store-wide history.
  defp fold_contacts(collapsed, []), do: collapsed

  defp fold_contacts(%{by_group: groups, rows: rows}, fresh) do
    {groups, rows} =
      fresh
      |> group_contacts()
      |> Enum.reduce({groups, rows}, fn {{author, action} = group, msgs}, {g, r} ->
        spates = merge_spates(Map.get(g, group, []), msgs, author, action)
        {Map.put(g, group, spates), Map.put(r, group, spates)}
      end)

    %{by_group: groups, rows: rows}
  end

  # A stored spate is the row an edit renders into, the bounds of the
  # edits it covers, and the feeds it named. Keeping the bounds instead
  # of the messages lets a later edit join the spate it belongs to: the
  # fold no longer re-reads a direction's whole history, and it no longer
  # holds one copy of the store's contact messages per fold.
  defp merge_spates(existing, msgs, author, action) do
    added =
      msgs
      |> Enum.map(fn msg -> {bump_ts(msg), msg} end)
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.map(fn {ts, msg} ->
        %{
          key: msg["key"],
          anchor_ts: ts,
          author: author,
          action: action,
          contacts: [content(msg)["contact"]],
          oldest_ts: ts
        }
      end)

    (existing ++ added)
    |> Enum.sort_by(& &1.anchor_ts, :desc)
    |> join_spates()
  end

  # Adjacent spates closer than the cooloff are one line — the same rule
  # spates/2 applies, measured from the newer spate's anchor.
  defp join_spates([]), do: []

  defp join_spates([first | rest]) do
    rest
    |> Enum.reduce([first], fn spate, [prev | acc] ->
      if prev.anchor_ts - spate.oldest_ts <= @contact_cooloff_ms do
        merged = %{
          prev
          | oldest_ts: spate.oldest_ts,
            contacts: Enum.uniq(prev.contacts ++ spate.contacts)
        }

        [merged | acc]
      else
        [spate, prev | acc]
      end
    end)
    |> Enum.reverse()
  end

  # Fold raw contact edits into one entry per author per direction per
  # spate, keyed by the direction. The entry carries the spate's anchor
  # (its newest edit, which positions the row) and the distinct feeds
  # that spate touched.
  defp collapse_contacts(msgs) do
    msgs
    |> group_contacts()
    |> Map.new(fn {group, group_msgs} -> {group, collapse_group(group, group_msgs)} end)
  end

  # Contact edits grouped by direction — the unit a fold touches. A batch
  # merges into the groups it names and leaves the rest alone.
  defp group_contacts(msgs) do
    msgs
    |> Enum.filter(fn msg ->
      contact = content(msg)["contact"]
      is_binary(msg["value"]["author"]) and is_binary(contact) and FeedId.valid?(contact)
    end)
    |> Enum.group_by(fn msg -> {msg["value"]["author"], contact_action(content(msg))} end)
  end

  # One direction's edits — newest first — folded into spate entries.
  defp collapse_group({author, action}, msgs) do
    msgs
    |> Enum.map(fn msg -> {bump_ts(msg), msg} end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> spates()
    |> Enum.map(fn [{anchor_ts, anchor} | _] = spate ->
      contacts =
        spate
        |> Enum.map(&content(elem(&1, 1))["contact"])
        |> Enum.uniq()

      %{
        key: anchor["key"],
        anchor_ts: anchor_ts,
        author: author,
        action: action,
        contacts: contacts,
        oldest_ts: spate |> List.last() |> elem(0)
      }
    end)
  end

  # The message a stored row stands for. A row keeps its anchor's key, its
  # time and whichever feed it named — the four things the row renders —
  # rather than the envelope itself, which carried a signature and chain
  # fields no view reads and cost most of a kilobyte per row over the
  # node's whole contact history.
  defp row_msg(%{key: key, anchor_ts: ts, author: author, contacts: contacts} = row) do
    %{
      "key" => key,
      "timestamp" => ts,
      "value" => %{
        "author" => author,
        "timestamp" => ts,
        "content" =>
          %{"type" => "contact", "contact" => List.first(contacts)}
          |> Map.merge(direction_fields(row.action))
      }
    }
  end

  # The direction the collapse kept, written back into the message the row
  # stands for. The row's sentence reads its verb from the message, and
  # the payload merges these anchors into the window, so a reply that
  # threads under one renders the anchor's own words: without the
  # direction the row has no verb and reads "edited their contact list
  # for" — naming no change at all. One clause per action `collapse_contacts`
  # can hold; a block names the block whatever else the edit retracts,
  # the same order `contact_verb/1` reads.
  defp direction_fields(:blocked), do: %{"blocking" => true}
  defp direction_fields(:unblocked), do: %{"blocking" => false}
  defp direction_fields(:followed), do: %{"following" => true}
  defp direction_fields(:unfollowed), do: %{"following" => false}

  # One collapsed spate as a feed row. Kept apart from the fold so a
  # stored collapse can be rendered into the payload without re-reading
  # the messages it came from.
  defp contact_row(
         %{anchor_ts: anchor_ts, action: action, contacts: contacts} = row,
         self_id
       ) do
    author = row.author

    build_entry(:contact, row_msg(row), anchor_ts, [author], 0, 0, [],
      self_id: self_id,
      rooted: true
    )
    |> Map.put(action, contacts)
    |> Map.put(:contact_action, action)
  end

  # Event messages of a type the views cannot name arrive in runs the same
  # way contact edits do. Folded into spates per author per family on the
  # same cooloff, one client session reads as one line instead of a wall
  # of "sent a … message" rows.
  #
  # The family is the key, not the protocol type: a reader who does not
  # implement the protocol has no use for the sub-type, so a movieclub/new
  # and a movieclub/review in the same minute are one thing done twice.
  # The sentence that anchors the row names the family for the same
  # reason.
  #
  # Only types with no sentence of their own are folded. A known type
  # names its own subject (pub host, channel, about target), so two of
  # them are two facts, not one repeated event.
  defp collapse_events(msgs) do
    msgs
    |> Enum.group_by(fn msg ->
      {msg["value"]["author"], MessageText.type_family(content(msg)["type"])}
    end)
    |> Enum.flat_map(fn {_group, group_msgs} ->
      group_msgs
      |> Enum.map(fn msg -> {bump_ts(msg), msg} end)
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> spates(@other_cooloff_ms)
      |> Enum.map(fn [{_ts, anchor} | _] = spate ->
        %{anchor: anchor, msgs: Enum.map(spate, &elem(&1, 1))}
      end)
    end)
  end

  # One collapsed event spate as a feed row. The newest message anchors
  # the row; the count tells the view to say the type was repeated.
  defp event_entry(%{anchor: anchor, msgs: msgs}, like_counts, self_id) do
    event_row(anchor, like_counts, self_id)
    |> Map.put(:other_count, length(msgs))
  end

  # One event message as its own row, for the types that already carry a
  # sentence of their own.
  defp event_row(msg, like_counts, self_id) do
    build_entry(
      :other,
      msg,
      bump_ts(msg),
      [msg["value"]["author"]],
      0,
      Map.get(like_counts, msg["key"] || "", 0),
      [],
      self_id: self_id,
      rooted: true,
      mentioned?: mentions_self?(msg, self_id)
    )
  end

  # Channel toggles arrive in runs the same way contact edits do: a client
  # subscribes to a set of channels in one sitting, and every toggle used to
  # make its own row. Folded per author per direction on the contact cooloff,
  # a run reads as one line naming the channels it touched, while a lone
  # toggle still says exactly which channel and which way.
  #
  # The direction is the row's key, as it is for contacts: a run of
  # unsubscribes must never read as subscribes.
  defp collapse_channels(msgs) do
    msgs
    |> Enum.filter(fn msg -> is_binary(msg["value"]["author"]) end)
    |> Enum.group_by(fn msg -> {msg["value"]["author"], channel_action(content(msg))} end)
    |> Enum.flat_map(fn {{author, action}, group} ->
      group
      |> Enum.map(fn msg -> {bump_ts(msg), msg} end)
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> spates()
      |> Enum.map(&channel_spate(&1, author, action))
    end)
  end

  # One direction's toggles — newest first — as a spate entry: the anchor
  # positions the row, the channels name what the run touched.
  defp channel_spate([{anchor_ts, anchor} | _] = spate, author, action) do
    channels =
      spate
      |> Enum.map(fn {_ts, msg} -> channel_name(content(msg)) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    %{
      key: anchor["key"],
      anchor_ts: anchor_ts,
      author: author,
      action: action,
      channels: channels,
      oldest_ts: spate |> List.last() |> elem(0)
    }
  end

  # One folded channel run as a feed row. The row keeps the anchor's key and
  # time and rebuilds the toggle it stands for, so the same `other_row` that
  # draws a single toggle draws the run, from the `:channels` it carries.
  defp channel_entry(%{anchor_ts: anchor_ts, action: action, channels: channels} = row, self_id) do
    c = %{"type" => "channel", "channel" => List.first(channels)}

    c =
      case action do
        :subscribed -> Map.put(c, "subscribed", true)
        :unsubscribed -> Map.put(c, "subscribed", false)
        _ -> c
      end

    msg = %{
      "key" => row.key,
      "timestamp" => anchor_ts,
      "value" => %{"author" => row.author, "timestamp" => anchor_ts, "content" => c}
    }

    build_entry(:other, msg, anchor_ts, [row.author], 0, 0, [],
      self_id: self_id,
      rooted: true
    )
    |> Map.put(:channels, channels)
    |> Map.put(:channel_action, action)
  end

  defp channel?(msg), do: content(msg)["type"] == "channel"

  # Which way a channel toggle went. A toggle that names neither reads as a
  # toggle, so it folds with the others but has no direction to show.
  defp channel_action(%{"subscribed" => true}), do: :subscribed
  defp channel_action(%{"subscribed" => false}), do: :unsubscribed
  defp channel_action(_content), do: :toggled

  # The channel's name without the protocol's leading #, so the sentence can
  # put one on: messages arrive both ways.
  defp channel_name(%{"channel" => channel}) when is_binary(channel) do
    case channel |> String.trim() |> String.trim_leading("#") do
      "" -> nil
      name -> name
    end
  end

  defp channel_name(_content), do: nil

  # Every message a game's store files, in either of the formats this node
  # reads: none of them is a timeline row.
  defp game_message?(msg) do
    content = content(msg)

    Backgammon.Game.message?(content) or
      Chess.message?(content)
  end

  # A type with no sentence of its own is opaque to the reader, so its
  # runs fold. `MessageText` owns the list, keeping the fold and the
  # rendering from drifting apart.
  defp unknown_type?(msg) do
    type = content(msg)["type"]
    is_binary(type) and not MessageText.labelled_type?(type)
  end

  # Split one direction's edits — newest first — into spates: edits no
  # further apart than the cooloff belong to the same spate, a longer gap
  # opens the next line. Each spate comes back newest first, so its head
  # is the row's anchor and its timestamps are the row's activity.
  defp spates(edits, cooloff \\ @contact_cooloff_ms) do
    {spates, current} =
      Enum.reduce(edits, {[], []}, fn {ts, _msg} = edit, {spates, current} ->
        case current do
          [{oldest, _} | _] when oldest - ts <= cooloff -> {spates, [edit | current]}
          [] -> {spates, [edit]}
          _ -> {[current | spates], [edit]}
        end
      end)

    spates = if current == [], do: spates, else: [current | spates]

    spates
    |> Enum.reverse()
    |> Enum.map(&Enum.reverse/1)
  end

  # Which way a contact edit went. Blocking wins: an edit may carry both
  # flags, and the block is the relationship that matters. An edit that
  # clears a block is its own direction too — reading it as a follow
  # would claim a relationship the reader just refused.
  defp contact_action(%{"blocking" => true}), do: :blocked
  defp contact_action(%{"following" => true}), do: :followed
  defp contact_action(%{"following" => false}), do: :unfollowed
  defp contact_action(%{"blocking" => false}), do: :unblocked
  defp contact_action(_), do: :followed

  defp build_entry(kind, msg, activity, participants, replies, likes, recent, opts) do
    self_id = Keyword.fetch!(opts, :self_id)

    %{
      kind: kind,
      msg: msg,
      activity: activity,
      participants: participants,
      replies: replies,
      likes: likes,
      recent: recent,
      self?: is_binary(self_id) and self_id in participants,
      mentioned?: Keyword.get(opts, :mentioned?, false),
      rooted?: Keyword.fetch!(opts, :rooted),
      root_key: Keyword.get(opts, :root_key)
    }
  end

  # A `roots` view item (thread summary + rollup extras) shaped exactly
  # like a feed row, so the timeline renders it with the same
  # components. private? marks it for the private badge.
  #
  # `count` is the thread model's reply total when the caller can see
  # the whole thread (see window_reply_counts/1); nil keeps the engine's
  # rollup, which is the only total left for a thread the window cannot
  # hold whole. The post page counts the same model, so the row and the
  # page cannot disagree over a thread the window carries.
  #
  # `mentioned?` comes from the view the row was fetched for: the
  # engine's mentionsFeed returns threads where any message names the
  # owner — including a reply this summary does not carry — so
  # membership in that feed is the answer, with the root's own text as
  # the fallback for every other view.
  @doc false
  def root_row(item, self_id, private?, count \\ nil, mentioned? \\ false) do
    msg = %{
      "key" => item["key"],
      "value" => item["value"],
      "timestamp" => item["timestamp"]
    }

    # Engine contract: latestReplies SELECTS the newest few but RETURNS
    # them oldest-first (rollups render in list order). Feed rows store
    # recent newest-first and the template reverses for display, so flip
    # here or the thread renders backwards — and keep the newest cap.
    recent =
      item["latestReplies"]
      |> List.wrap()
      |> Enum.reverse()
      |> Enum.take(3)
      |> Enum.map(&with_reply_to(&1, item["key"]))

    replies = count || item["totalReplies"] || 0
    author = value_of(msg)["author"]

    activity =
      [bump_ts(msg) | Enum.map(recent, &bump_ts/1)]
      |> Enum.max()

    row =
      build_entry(
        if(replies > 0, do: :thread, else: :post),
        msg,
        activity,
        [author],
        replies,
        0,
        recent,
        self_id: self_id,
        rooted: true,
        mentioned?: mentioned? or mentions_self?(msg, self_id)
      )

    if private?, do: Map.put(row, :private?, true), else: row
  end

  # Everyone in the thread: reply authors plus the root's author.
  defp thread_participants(group, root_msg) do
    authors = Enum.map(group, & &1["value"]["author"])
    authors = if root_msg, do: authors ++ [root_msg["value"]["author"]], else: authors
    Enum.uniq(authors)
  end

  defp maybe_cons(nil, list), do: list
  defp maybe_cons(head, list), do: [head | list]

  # Names us anywhere in the post: its raw text (markdown link targets
  # include the full id, e.g. [@dtBy](@DgsA...=.ed25519)) or the
  # structured `mentions` list, where other clients put the link and
  # leave the text as the name alone. The engine's mentionsFeed already
  # keys on that list; matching it here keeps the tab's row filter from
  # dropping what the feed returns.
  defp mentions_self?(msg, self_id) when is_binary(self_id) do
    c = content(msg)
    text_mentions?(c["text"], self_id) or listed_mention?(c["mentions"], self_id)
  end

  defp mentions_self?(_msg, _self_id), do: false

  defp text_mentions?(text, self_id) when is_binary(text), do: String.contains?(text, self_id)
  defp text_mentions?(_text, _self_id), do: false

  defp listed_mention?(links, self_id) when is_list(links) do
    Enum.any?(links, &match?(%{"link" => ^self_id}, &1))
  end

  defp listed_mention?(_links, _self_id), do: false

  # The thread a message belongs to, following get-root.js: posts → root,
  # rootless posts → their own key (so a thread with replies yields ONE
  # row, never a standalone duplicate of its root), abouts → about when
  # it references a message. Votes are not grouped (they never become
  # rows); they only contribute like counts.
  #
  # Roots are chain-normalized: when only part of a conversation's chain
  # is in the window, walk up through post parents (a `branch`-named
  # parent, then `root`) so every piece groups under one key — otherwise
  # an intermediate parent heads its own row while the replies it spawned
  # head another (the split conversations bug). A parent the window has
  # already aged out is answered from the thread graph. The LiveView's
  # search keys rows by the same answer, so a nested reply lands on its
  # thread's row there too.
  @doc false
  def thread_root(msg, by_key), do: thread_root(msg, by_key, %{})

  @doc false
  def thread_root(msg, by_key, roots) do
    c = content(msg)

    case c["type"] do
      "post" -> post_thread_root(c, msg, by_key, roots)
      "about" -> about_thread_root(c, by_key)
      _ -> nil
    end
  end

  # A previewed reply that answers another reply says which message it
  # answers; the row's index supplies the name. A reply to the thread's
  # head needs no marker — the head is the row itself.
  defp with_reply_to(reply, root_key) do
    case parent_key(reply) do
      nil -> reply
      ^root_key -> reply
      parent -> Map.put(reply, :reply_to, parent)
    end
  end

  defp post_thread_root(c, msg, by_key, roots) do
    cond do
      msg_id?(c["fork"]) and heads?(c["fork"], by_key) -> c["fork"]
      parent = parent_key(msg) -> walk_root(parent, by_key, roots)
      is_binary(msg["key"]) -> msg["key"]
      true -> nil
    end
  end

  # The message a post answers. `branch` is the protocol's parent pointer:
  # a key, or a list of keys when one reply answers several messages. Of
  # several, the last one named threads the reply — the most recent message
  # answered — so indentation is the same on every read. `branch` is absent
  # from clients that pin `root` to the message being answered instead of
  # the thread's head, so `root` is the fallback. `fork` names the head
  # itself and is handled before this — it is never a parent.
  @doc false
  def parent_key(msg) do
    c = content(msg)

    branches =
      case c["branch"] do
        list when is_list(list) -> Enum.reverse(list)
        branch -> [branch]
      end

    (branches ++ [c["root"]])
    |> Enum.find(fn key -> is_binary(key) and key != msg["key"] and msg_id?(key) end)
  end

  # Pull the conversation a lone reply names into the window.
  #
  # `thread_root/3` answers with a key the window does not hold when a
  # reply's parent has aged out and the graph has never seen it. That key
  # is the post the reader is told is missing, so it is fetched from the
  # engine and joined to the window; the next round resolves the chain
  # from there — a parent that is itself a reply names the hop above it,
  # and the walk ends at the thread's head. Fetched bodies are remembered
  # in `adopted`, so later reloads rebuild the same thread without asking
  # again; a key the store cannot answer is remembered as tried instead.
  defp adopt_missing(state) do
    adopted = Map.get(state, :adopted, %{})
    state = %{state | acc: merge_adopted(state.acc, adopted)}
    adopt_pass(state, @adopt_messages)
  end

  defp adopt_pass(state, 0), do: state

  defp adopt_pass(state, budget) do
    case missing_head(state) do
      nil -> state
      key -> state |> adopt_head(key) |> adopt_pass(budget - 1)
    end
  end

  # The first key a post names as its head that the window holds no body
  # for — and has not already asked about. A rootless post answers with
  # its own key, which is in the window, so it never asks for anything.
  defp missing_head(state) do
    by_key = Map.new(state.acc, fn msg -> {msg["key"], msg} end)
    roots = thread_roots(state)
    tried = Map.get(state, :adopt_tried, MapSet.new())

    state.acc
    |> Enum.reduce_while(nil, fn msg, nil ->
      with true <- post?(msg),
           key when is_binary(key) <- thread_root(msg, by_key, roots),
           false <- Map.has_key?(by_key, key),
           false <- MapSet.member?(tried, key) do
        {:halt, key}
      else
        _ -> {:cont, nil}
      end
    end)
  end

  defp adopt_head(state, key) do
    tried = MapSet.put(Map.get(state, :adopt_tried, MapSet.new()), key)
    tried = if MapSet.size(tried) > @adopt_tried_cap, do: MapSet.new([key]), else: tried
    state = Map.put(state, :adopt_tried, tried)

    case get_msg(state.client, key, @adopt_timeout) do
      nil ->
        state

      msg ->
        state
        |> Map.put(:acc, [msg | state.acc])
        |> Map.put(:adopted, remember_adopted(state, key, msg))
    end
  end

  defp remember_adopted(state, key, msg) do
    adopted = Map.get(state, :adopted, %{})

    if map_size(adopted) >= @adopted_cap do
      adopted
    else
      Map.put(adopted, key, msg)
    end
  end

  # A fetched body joins the window for every pass that follows, so the
  # reload heartbeat cannot age it back out of the thread it completes.
  defp merge_adopted(acc, adopted) when map_size(adopted) == 0, do: acc

  defp merge_adopted(acc, adopted) do
    have = MapSet.new(acc, & &1["key"])

    Enum.reduce(adopted, acc, fn {_key, msg}, acc ->
      if MapSet.member?(have, msg["key"]), do: acc, else: [msg | acc]
    end)
  end

  # key → the thread head that key belongs to, for every post the fold has
  # seen. Message bodies age out of the window; the skeleton does not, so
  # retention drops bytes without splitting a conversation.
  @doc false
  def fold_thread_roots(acc, roots) do
    by_key = Map.new(acc, fn msg -> {msg["key"], msg} end)

    roots =
      Enum.reduce(acc, roots, fn msg, graph ->
        with key when is_binary(key) <- msg["key"],
             true <- post?(msg),
             root when is_binary(root) <- thread_root(msg, by_key, graph) do
          Map.put(graph, key, root)
        else
          _ -> graph
        end
      end)

    if map_size(roots) > @thread_graph_cap do
      Map.take(roots, Map.keys(by_key))
    else
      roots
    end
  end

  # key → the message a post answers, for every post the fold has seen.
  # The head alone says which conversation a reply belongs to; this says
  # where inside it, so a parent the next session cannot load does not
  # flatten the answers under it.
  @doc false
  def fold_thread_parents(acc, parents) do
    by_key = Map.new(acc, fn msg -> {msg["key"], msg} end)

    parents =
      Enum.reduce(acc, parents, fn msg, graph ->
        with key when is_binary(key) <- msg["key"],
             true <- post?(msg),
             parent when is_binary(parent) <- parent_key(msg) do
          Map.put(graph, key, parent)
        else
          _ -> graph
        end
      end)

    if map_size(parents) > @thread_graph_cap do
      Map.take(parents, Map.keys(by_key))
    else
      parents
    end
  end

  defp thread_roots(state), do: Map.get(state, :thread_roots, %{})
  defp thread_parents(state), do: Map.get(state, :thread_parents, %{})

  # A message's thread: the graph's answer for a window post (the fold's
  # own resolution) walked one more time, then the live walk for anything
  # the graph does not hold, then the post an edit revises.
  #
  # The graph's answer is walked rather than trusted: an entry recorded
  # before a message's parent arrived names the parent as the head, and
  # taking it as it stands splits that conversation into a row for the
  # parent and another for the head that arrived later. The window can
  # resolve the rest, so it does.
  defp folded_root(msg, by_key, roots, edit_index) do
    stored_root(Map.get(roots, msg["key"]), by_key, roots) ||
      thread_root(msg, by_key, roots) ||
      edit_thread(msg, by_key, edit_index)
  end

  # A stored root the window still holds is a hop, not an answer: walk from
  # it the way any other chain is walked. A root the window has aged out is
  # answered from the graph, as before. A root neither the window nor the
  # graph can place says nothing, so the message's own chain, which is
  # current, answers instead.
  defp stored_root(root, by_key, roots) when is_binary(root) do
    case walk_root(root, by_key, roots) do
      ^root -> if Map.has_key?(by_key, root), do: root
      walked -> walked
    end
  end

  defp stored_root(_root, _by_key, _roots), do: nil

  # Only what a fold changed goes to disk; a fold that trimmed the graph
  # to its cap rewrites the file, so the stored copy cannot outgrow the
  # window it describes. A head and a parent travel together: a message
  # whose head is unchanged can still be the first time its parent is
  # known.
  defp persist_thread_roots(previous, roots, previous_parents, parents) do
    if map_size(roots) < map_size(previous) do
      ThreadGraph.rewrite(
        Map.new(roots, fn {key, root} -> {key, {root, Map.get(parents, key)}} end)
      )
    else
      roots
      |> Enum.reject(fn {key, root} ->
        Map.get(previous, key) == root and Map.get(previous_parents, key) == Map.get(parents, key)
      end)
      |> Enum.map(fn {key, root} ->
        parent = Map.get(parents, key) || Map.get(previous_parents, key)
        {key, root, parent}
      end)
      |> ThreadGraph.put()
    end
  end

  # An about joins the conversation of the message it references, when that
  # message is a post. An about of a tag, a contact or another event has no
  # conversation to join — grouping under its key made that message the head
  # of a "thread" it never headed.
  defp about_thread_root(c, by_key) do
    about = c["about"]
    if msg_id?(about) and heads?(about, by_key), do: about
  end

  # Bounded upward walk: posts only; stop at a non-post or rootless
  # parent, on revisit, or at depth 32 so a cyclic or pathological chain
  # can never hang the finalize pass. A parent the window has aged out is
  # answered from the thread graph, so its body is not needed to keep the
  # conversation whole.
  defp walk_root(root, by_key, roots, seen \\ MapSet.new(), depth \\ 0) do
    parent = Map.get(by_key, root)

    cond do
      MapSet.member?(seen, root) or depth >= @thread_root_depth ->
        root

      parent == nil ->
        Map.get(roots, root, root)

      post?(parent) ->
        case parent_key(parent) do
          nil -> root
          up -> walk_root(up, by_key, roots, MapSet.put(seen, root), depth + 1)
        end

      true ->
        # The parent is in the window and is not a post, so no conversation
        # hangs from it. Answering with its key headed a "thread" with a
        # contact, an about or a vote at the top, drawing that message a
        # second time; the reply stands on its own instead.
        nil
    end
  end

  # Only a post heads a conversation. A key the window does not hold is
  # still a candidate — its body is not needed to keep its replies
  # together — but one the window can read has to be a post.
  defp heads?(key, by_key) do
    case Map.get(by_key, key) do
      nil -> true
      msg -> post?(msg)
    end
  end

  defp msg_id?(<<"%", _::binary>> = id), do: String.ends_with?(id, ".sha256")
  defp msg_id?(_), do: false

  defp edit?(msg), do: content(msg)["type"] == "post-edit"

  # key → the post an edit revises. revisionRoot is the protocol's own
  # pointer; revisionBranch and root cover clients that set only one.
  defp edit_index(acc) do
    Enum.reduce(acc, %{}, fn
      msg, idx ->
        if key = edit_target_key(msg) do
          Map.put(idx, msg["key"], key)
        else
          idx
        end
    end)
  end

  defp edit_target_key(msg) do
    if edit?(msg) do
      c = content(msg)
      key = c["revisionRoot"] || c["revisionBranch"] || c["root"]
      if msg_id?(key), do: key
    end
  end

  # The thread an edit belongs to. Revisions point at the post they
  # revise, so resolve that post the same way a reply resolves its root:
  # an edit of a rootless post heads that post's row, an edit of a reply
  # joins the reply's thread. A target outside the window resolves to the
  # thread root the edit drain recorded for it, so a late edit still lands
  # in its conversation.
  defp edit_thread(msg, by_key, edit_index) do
    with true <- edit?(msg),
         target when is_binary(target) <- Map.get(edit_index, msg["key"]) do
      edit_target_thread(target, by_key)
    else
      _ -> nil
    end
  end

  # A revision of a post joins that post's conversation. A revision of
  # anything else — a contact, an about — has no conversation to join:
  # the message it revises is not a post, so the revision stands on its
  # own rather than threading under it.
  defp edit_target_thread(target, by_key) do
    case Map.get(by_key, target) do
      nil -> MessageIndex.edit_thread_root(target)
      target_msg -> if post?(target_msg), do: thread_root(target_msg, by_key) || target
    end
  end

  # A message its own author has asked readers to drop. The index answers
  # who wrote the tombstone; when that is not the message's author the
  # delete is not honoured, so anyone can delete their own and no one
  # else's.
  defp tombstoned?(msg) do
    case MessageIndex.deleted_by(msg["key"]) do
      nil -> false
      deleter -> deleter == value_of(msg)["author"]
    end
  end

  # Mirrors silkpurse_threads' sort_ts/2 — the engine's own bump metric —
  # so client and engine agree on feed order. min(claimed, received)
  # contains future-dated claimed times without a `now` dependency: the
  # same message always gets the same activity across rebuilds, so rows
  # can't drift on heartbeats. Either side falls back when unreadable,
  # exactly as the engine does. Public (with @doc false) because the
  # collapsed row's previews sort by it too.
  @doc false
  def bump_ts(msg) do
    claimed = msg["value"]["timestamp"]
    received = msg["timestamp"]

    cond do
      is_number(claimed) and is_number(received) -> min(round(claimed), round(received))
      is_number(claimed) -> round(claimed)
      is_number(received) -> round(received)
      true -> 0
    end
  end

  defp vote?(msg), do: content(msg)["type"] == "vote"
  defp contact?(msg), do: content(msg)["type"] == "contact"
  defp post?(msg), do: content(msg)["type"] == "post"
  defp boxed?(msg), do: is_binary(value_of(msg)["content"])

  # The one definition of a thread's reply count: every reply the thread
  # model seats, counted once. The timeline row and the post viewer both
  # take their number from here, so a thread cannot show two totals.
  @doc false
  def reply_count(replies) when is_list(replies), do: length(replies)

  # The reply total as the interface says it: how busy the thread reads,
  # not a number to check. Past a handful the exact figure stops being
  # the point, so a big thread is counted the way people count — see
  # CountWords. The row and the post viewer share the phrasing so one
  # thread cannot describe itself two ways.
  #
  # The phrase has to stand on its own wherever it lands: beside the
  # hearts under a post, and as a caption in the thread rail, where no
  # sentence surrounds it for a verb to belong to. So it stays a count,
  # and a single reply reads "single reply" — "a reply" is a fragment where
  # the reader is looking for a figure.
  @doc false
  def reply_summary(1), do: "single reply"

  def reply_summary(count) when is_integer(count),
    do: CountWords.phrase(count, "reply", "replies")

  # Per-thread reply totals, folded onto the thread each reply really
  # belongs to: a plain reply names it in root, a patchwork fork names its
  # parent there and the thread in fork, and the normalizer resolves both.
  # Only post messages count — votes and abouts share the root but answer
  # nothing.
  @doc false
  def reply_counts(acc) do
    by_key = Map.new(acc, &{&1["key"], &1})

    acc
    |> Enum.filter(fn msg -> post?(msg) and msg_id?(content(msg)["root"]) end)
    |> Enum.frequencies_by(fn msg -> thread_root(msg, by_key) end)
  end

  # Per-thread reply totals for the threads whose head the window still
  # holds — the ones the post page can seat whole. A row built from the
  # roots view takes its total from here rather than the engine rollup,
  # which never saw the window's forks; a thread the window does not
  # head keeps the engine's total.
  defp window_reply_counts(state) do
    window = post_window(state)
    heads = MapSet.new(window, & &1["key"])

    window
    |> reply_counts()
    |> Map.take(MapSet.to_list(heads))
  end

  # A row's like total: the seed already covers the root key, so the
  # in-window root is skipped — re-adding it per member double-counted
  # likes on every rooted row (the "likes exactly 2x" bug).
  defp thread_likes(group, root_key, like_counts) do
    Enum.reduce(group, Map.get(like_counts, root_key, 0), fn msg, acc ->
      if msg["key"] == root_key do
        acc
      else
        acc + Map.get(like_counts, msg["key"] || "", 0)
      end
    end)
  end

  # Per-target like state: `%{target => %{author => {timestamp, value}}}`.
  # The latest vote per author wins, so an unlike lands even though both
  # messages sit in the window; a positive value likes and anything else
  # retracts (silkpurse_likes' rule).
  @doc false
  def likes_state(acc) do
    Enum.reduce(acc, %{}, &add_vote/2)
  end

  defp add_vote(msg, likes) do
    c = content(msg)
    author = msg["value"]["author"]
    link = vote_link(c)

    if c["type"] == "vote" and is_binary(link) and is_binary(author) do
      put_vote(likes, link, author, vote_ts(msg), vote_value(c))
    else
      likes
    end
  end

  defp put_vote(likes, link, author, ts, value) do
    entry = {ts, value}
    by_author = Map.get(likes, link, %{})

    by_author =
      case Map.get(by_author, author) do
        {prev_ts, _prev} when prev_ts > ts -> by_author
        _ -> Map.put(by_author, author, entry)
      end

    Map.put(likes, link, by_author)
  end

  @doc false
  def like_counts(likes) do
    Enum.reduce(likes, %{}, fn {link, by_author}, counts ->
      n = Enum.count(by_author, fn {_author, {_ts, value}} -> is_number(value) and value > 0 end)
      if n > 0, do: Map.put(counts, link, n), else: counts
    end)
  end

  # Bound on the `content.root` walk in resolve_thread_root/6 — exposed so
  # a test can pin it without hardcoding the number twice.
  @doc false
  def thread_root_depth, do: @thread_root_depth

  # The same votes as like_counts/1, but as the liker ids themselves,
  # newest voter first — the feed shows who liked, not how many.
  @doc false
  def like_authors(likes) do
    Enum.reduce(likes, %{}, fn {link, by_author}, acc ->
      authors =
        by_author
        |> Enum.filter(fn {_author, {_ts, value}} -> is_number(value) and value > 0 end)
        |> Enum.sort_by(fn {author, {ts, _}} -> {ts, author} end, :desc)
        |> Enum.map(&elem(&1, 0))

      if authors == [], do: acc, else: Map.put(acc, link, authors)
    end)
  end

  @doc false
  def my_likes(likes, self_id) when is_binary(self_id) do
    likes
    |> Enum.filter(fn {_link, by_author} ->
      case Map.get(by_author, self_id) do
        {_ts, value} -> is_number(value) and value > 0
        nil -> false
      end
    end)
    |> Enum.map(&elem(&1, 0))
  end

  def my_likes(_likes, _self_id), do: []

  # Vote content appears in three shapes: this network's nested
  # {type, vote: {link, value}}, the classic js-client
  # {type, value: {link, value}}, and a flat {type, link}. Read all.
  @doc false
  def vote_link(c) do
    cond do
      is_map(c["vote"]) and is_binary(c["vote"]["link"]) -> c["vote"]["link"]
      is_map(c["value"]) and is_binary(c["value"]["link"]) -> c["value"]["link"]
      is_binary(c["link"]) -> c["link"]
      true -> nil
    end
  end

  defp vote_value(c) do
    value =
      cond do
        is_map(c["vote"]) -> c["vote"]["value"]
        is_map(c["value"]) -> c["value"]["value"]
        true -> nil
      end

    if is_number(value), do: value, else: 1
  end

  defp vote_ts(msg) do
    case msg["value"]["timestamp"] do
      t when is_number(t) -> t
      _ -> 0
    end
  end

  # key → author for the rows going out, so a vote/about/edit row can
  # name its target. Scoped to the keys those rows can ask about: the
  # rendered messages, their previewed replies, and the message keys
  # their content names. The full pass merges the store-wide contact
  # drain into `acc` — 200k+ messages — so a map over all of it was a
  # store-sized payload that grew with the store and slowed every mount;
  # the window only ever looks its own keys up.
  defp author_index(acc, feed, messages) do
    by_key = author_by_key(acc)
    wanted = referenced_keys(feed, messages)

    wanted
    |> Enum.reduce(%{}, fn key, idx ->
      case Map.fetch(by_key, key) do
        {:ok, author} -> Map.put(idx, key, author)
        :error -> idx
      end
    end)
  end

  # The rendered messages and their previewed replies, plus every message
  # key their content can reach for. The target set comes from
  # `MessageText.target_keys/1` — the same definition the sentences use
  # to read the index, so the payload is built for exactly the keys the
  # render resolves. A hand-written field list here would drift from the
  # labels silently, and the sentence would fall back to its general
  # phrase with no test failing.
  #
  # Targets are taken from every message the render describes: each row's
  # own message, its previewed replies, and the flat list's rows. A reply
  # preview is described exactly like a row (a block, a like, an edit all
  # describe themselves), so its target needs a seat in the index too.
  defp referenced_keys(feed, messages) do
    rendered = Enum.map(messages, & &1["key"])

    row_msgs =
      Enum.flat_map(feed, fn row ->
        [row[:msg] | Map.get(row, :recent, [])]
      end)

    described = row_msgs ++ messages

    keys =
      Enum.flat_map(feed, fn row ->
        msg = row[:msg] || %{}
        recent = Map.get(row, :recent, [])
        [msg["key"], row[:root_key] | Enum.flat_map(recent, &[&1["key"], &1[:reply_to]])]
      end)

    targets =
      described
      |> Enum.flat_map(&MessageText.target_keys/1)
      |> Enum.filter(&msg_key?/1)

    Enum.uniq(rendered ++ keys ++ targets)
  end

  defp msg_key?(<<"%", _::binary>> = id), do: String.ends_with?(id, ".sha256")
  defp msg_key?(_), do: false

  defp author_by_key(acc) do
    Enum.reduce(acc, %{}, fn msg, idx ->
      case {msg["key"], msg["value"]["author"]} do
        {k, a} when is_binary(k) and is_binary(a) -> Map.put_new(idx, k, a)
        _ -> idx
      end
    end)
  end

  defp content(msg) do
    case msg do
      %{"value" => %{"content" => c}} when is_map(c) -> c
      _ -> %{}
    end
  end

  # The message's value map, or nil when the envelope has none. Readers
  # use this instead of msg["value"] directly: indexing a non-map (a
  # corrupt value that arrived as a string, say) raises rather than
  # answering nil, and every caller here wants "absent" over a crash.
  defp value_of(%{"value" => v}) when is_map(v), do: v
  defp value_of(_msg), do: nil

  # A post's text is a binary or it is nothing. A corrupt record with,
  # say, a number there would otherwise reach the row templates and the
  # markdown renderer, which expect to slice a string; dropping the key
  # makes it a textless post — the case the feed already has a
  # description for — rather than a crash. Only the offending messages
  # are rebuilt.
  defp sanitize_text(%{"value" => %{"content" => %{"text" => t} = c} = v} = msg)
       when not is_binary(t) do
    %{msg | "value" => %{v | "content" => Map.delete(c, "text")}}
  end

  defp sanitize_text(msg), do: msg

  # A payload message trimmed to only what the LiveView's search reads:
  # the key (rootless posts key a row by it), the author, and the post
  # text's type/root. Everything else — signature, previous, hash, the
  # full value — is carried in the feed rows and never searched, so it
  # only ever rode along as bytes on first paint.
  #
  # The event types the feed renders as a sentence (not as a post) keep
  # the few extra fields that sentence is built from, so the row can
  # name what actually happened — "announced the pub pub.freesocial.co",
  # "set Alice's display name", "edited their post" — instead of
  # echoing the protocol type at the reader. Posts carry no extra cost:
  # this branch only fires for the event types below.
  #
  # The target-carrying fields (`about`, `link`, the edit's root fields)
  # come from `MessageText.target_fields/1` — the same definition the
  # sentences read and the index is built from — so a projection can
  # never strip a key the index was built to answer. Only the
  # non-target extras a sentence names are listed here.
  @event_sentence_fields %{
    "about" => ["name", "description"],
    "pub" => ["address"],
    "room/alias" => ["alias", "aliasURL", "room", "action"]
  }

  @event_projection_types ~w(about pub room/alias post-edit)

  @event_projection_fields Map.new(@event_projection_types, fn type ->
                             {type,
                              Enum.uniq(
                                MessageText.target_fields(type) ++
                                  Map.get(@event_sentence_fields, type, [])
                              )}
                           end)

  @doc false
  def event_projection_fields, do: @event_projection_fields

  # The store-wide game drain: the backlog bounded by the cursor, then a
  # live tail on the same ref so a challenge or move published later still
  # lands without a re-walk. Both games open the same way; only the type,
  # the store and the ref's name differ.
  # The network's own chess, four types and four tails behind one
  # connection. Each resumes from its own cursor, so only what is new is
  # walked after the first pass.

  defp open_backgammon(state), do: open_game_drain(state, :backgammon)

  defp open_chess(state) do
    # `chess/*` is the namespace this node publishes; the four canonical
    # network names and their `ssb_`-prefixed spelling are each a drain of
    # their own. Every source carries its own cursor, so one format's backlog
    # can never hide another's.
    state = Enum.reduce(@chess_sources, state, &open_single_chess_drain(&2, &1))

    # `open_once` keys off this marker, so any open stream is enough to keep
    # the next heartbeat from walking the store again.
    case Enum.find_value(@chess_sources, &Map.get(state, chess_ref_field(&1))) do
      nil -> state
      ref -> Map.put(state, :chess_ref, ref)
    end
  end

  # The walk is a plain request — no `live` — so the engine answers with the
  # backlog and then ends the stream. Asking for the backlog and the tail in
  # the same breath lost the backlog: the engine answered with its sync
  # marker straight away and nothing else, and the stream stayed open as a
  # tail that had never been shown anything.
  defp open_single_chess_drain(state, source) do
    if Map.get(state, chess_ref_field(source)) != nil do
      state
    else
      {client, state} = game_endpoint(state, :chess_client)

      with true <- is_pid(client),
           {:ok, ref} <-
             Client.stream(client, ["messagesByType"], chess_walk_args(source), self()) do
        state
        |> Map.put(chess_ref_field(source), ref)
        |> Map.put(chess_buf_field(source), [])
        |> Map.put(chess_snapshot_field(source), true)
      else
        _ -> state
      end
    end
  catch
    _, _ -> state
  end

  defp chess_walk_args(source) do
    base = %{"type" => source}

    case MessageIndex.cursor(source) do
      nil -> [base]
      ts -> [Map.put(base, "gt", ts)]
    end
  end

  # The tail only: it carries what is published after the walk, and its sync
  # marker says only that the tail is live.
  defp open_chess_tail(state, source) do
    {client, state} = game_endpoint(state, :chess_client)

    with true <- is_pid(client),
         {:ok, ref} <-
           Client.stream(
             client,
             ["messagesByType"],
             [%{"type" => source, "live" => true}],
             self()
           ) do
      state
      |> Map.put(chess_ref_field(source), ref)
      |> Map.put(chess_buf_field(source), [])
      |> Map.put(chess_snapshot_field(source), false)
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  defp open_game_drain(state, kind) do
    {client, state} = game_endpoint(state, game_client_field(kind))
    type = game_type(kind)
    params = live_by_type(type, MessageIndex.cursor(type))

    with true <- is_pid(client),
         {:ok, ref} <- Client.stream(client, ["messagesByType"], params, self()) do
      state
      |> Map.put(game_ref_field(kind), ref)
      |> Map.put(game_buf_field(kind), [])
      |> Map.put(game_snapshot_field(kind), true)
    else
      _ -> state
    end
  catch
    _, _ -> state
  end

  defp search_projection(msg, roots) do
    c = content(msg)
    # fork rides along: it is one hop to the thread a nested reply belongs
    # to, where the root chain can only reach it while the parent is still
    # in the window.
    base = ["type", "text", "root", "fork"]

    fields =
      case c do
        %{"type" => type} when is_binary(type) ->
          Map.get(@event_projection_fields, type, [])

        _ ->
          []
      end

    projected = %{
      "key" => msg["key"],
      "value" => %{
        "author" => msg["value"]["author"],
        # The post viewer also draws a thread from this copy: the stamp stays.
        "timestamp" => msg["value"]["timestamp"],
        "content" => Map.take(c, base ++ fields)
      }
    }

    # The head the fold gave this message travels with it: search needs the
    # row a message belongs to, and a walk over the window cannot always
    # find it — a parent ages out, and the payload drops branch. One short
    # key per message buys the answer outright, on heads as well as replies
    # (a row whose head is outside the page being filtered still has to be
    # named), and it is smaller than any map keyed by message key would be.
    case Map.get(roots, msg["key"]) do
      root when is_binary(root) -> Map.put(projected, "root_key", root)
      _ -> projected
    end
  end

  defp reconnect(state) do
    {:noreply, reset_connection(state)}
  end

  defp reset_connection(state) do
    schedule_reconnect()
    # The pages that rode this connection are lost with it; those on the
    # dedicated pages connection keep coming, so that one is left up.
    client = state.client
    state = stop_client(state)
    state = fail_pages(state, client, :offline)

    # The append push rode the dropped client; reopen with the new one.
    # Set through Map.put, not the %{state | …} update: handlers also run
    # against hand-built state in tests, which may not carry the field.
    %{
      state
      | status: :connecting,
        client: nil,
        contacts_ref: nil,
        contacts_primed?: false,
        pending: %{},
        abandoned: MapSet.new(),
        blob_ls_ref: nil
    }
    |> Map.put(:latest_ref, nil)
  end

  # A reconnect drops the client. If it is still alive — the whoami
  # path can fail while the socket is fine — nothing else will ever
  # stop it: it holds its connection and keeps streaming into refs this
  # process no longer tracks, so every item it delivers lands as a
  # "stray" while the next connection duplicates the work. The client
  # is linked, so a dead one has already told us via :EXIT; GenServer.stop
  # exits on a dead pid, so only touch a live one.
  defp stop_client(%{client: pid} = state) when is_pid(pid) do
    if Process.alive?(pid), do: Client.stop(pid)
    %{state | client: nil}
  catch
    :exit, _ -> %{state | client: nil}
  end

  defp stop_client(state), do: %{state | client: nil}

  defp schedule_reconnect, do: Process.send_after(self(), :connect, 3_000)

  defp update_peer_recency(state, _old_net, nil), do: state

  defp update_peer_recency(state, old_net, new_net) do
    now = System.system_time(:millisecond)

    old_conns = connections_of(old_net || %{})
    new_conns = connections_of(new_net)
    addrs_by_id = conn_addrs_index(new_net)

    meta =
      state
      |> Map.get(:peer_meta, %{})
      |> update_conns_recency(new_conns, old_conns, addrs_by_id, now)
      |> update_dial_outcomes(new_net)

    if meta != Map.get(state, :peer_meta, %{}) do
      state = %{state | peer_meta: meta, net_dirty: true}
      maybe_persist_peer_meta(state)
    else
      state
    end
  end

  # A live session is remembered under two kinds of key: the peer's feed
  # id, and every network address we hold for it. The constellation's
  # reached ring reads connection recency off the address, so filing the
  # session there is what lets a peer that drops off the live ring fall
  # outward to "reached" instead of vanishing — a feed id alone is a key
  # none of those readers consult.
  defp update_conns_recency(meta, new_conns, old_conns, addrs_by_id, now) do
    Enum.reduce(new_conns, meta, fn id, acc ->
      was_connected = id in old_conns
      keys = [id | Map.get(addrs_by_id, id, [])]
      Enum.reduce(keys, acc, &stamp_session(&1, &2, was_connected, now))
    end)
  end

  # One key's share of a live session: stamp the connection time (once,
  # so a session in progress keeps the moment it opened) and bump the
  # activity time on every poll it is still connected.
  defp stamp_session(key, acc, was_connected, now) do
    m = HighWire.PeersMeta.get(acc, key)

    m1 =
      if was_connected and Map.has_key?(m, "last_connected_at") do
        m
      else
        Map.put(m, "last_connected_at", now)
      end

    Map.put(acc, key, Map.put(m1, "last_activity_at", now))
  end

  # Feed id -> every `net:` address the report's address book holds for
  # it: the mapping that lets a live session's recency be filed under the
  # address the reached ring reads. A peer reached over several routes
  # (say LAN and public) keeps them all, so whichever address the ladder
  # draws is the one carrying the recency.
  defp conn_addrs_index(%{"knownPeers" => peers}) when is_list(peers) do
    Enum.reduce(peers, %{}, fn
      %{"address" => "net:" <> _ = addr}, acc ->
        case shs_id(addr) do
          nil -> acc
          id -> Map.update(acc, id, [addr], &[addr | &1])
        end

      _, acc ->
        acc
    end)
  end

  defp conn_addrs_index(_net), do: %{}

  # The dial ledger is the engine's own record of how an address
  # behaved: `attempts` counts consecutive failures since its last
  # handshake, and `lastOk` is when it last completed one — 0, the
  # column's default, when it never has. Only the handful of most
  # recent rows ride the report, so remember each verdict as it passes:
  # a row that rotates out must not take its answer with it. A success
  # is remembered for good (the key is the max ever seen), because an
  # address that has answered once is not an address that never will;
  # the failure count tracks the latest row.
  defp update_dial_outcomes(meta, %{"dialTry" => rows}) when is_list(rows) do
    Enum.reduce(rows, meta, fn
      %{"addr" => addr} = row, acc when is_binary(addr) ->
        m = HighWire.PeersMeta.get(acc, addr)
        m = put_dial_attempts(m, row["attempts"])
        m = put_dial_ok_at(m, row["lastOk"])
        Map.put(acc, addr, m)

      _, acc ->
        acc
    end)
  end

  defp update_dial_outcomes(meta, _net), do: meta

  defp put_dial_attempts(m, attempts) when is_integer(attempts),
    do: Map.put(m, "dial_attempts", attempts)

  defp put_dial_attempts(m, _attempts), do: m

  defp put_dial_ok_at(m, ok) when is_integer(ok) and ok > 0,
    do: Map.put(m, "dial_ok_at", max(ok, m["dial_ok_at"] || 0))

  defp put_dial_ok_at(m, _ok), do: m

  defp build_cache_peer(addr, v) do
    p = %{"address" => addr}
    p = if s = v["source"], do: Map.put(p, "source", s), else: p
    p = if seen = v["last_seen_at"], do: Map.put(p, "last_seen_at", seen), else: p
    p = if act = v["last_activity_at"], do: Map.put(p, "last_activity_at", act), else: p
    p = if conn = v["last_connected_at"], do: Map.put(p, "last_connected_at", conn), else: p
    p
  end

  # Connected first, then most recent state change (or cached recency),
  # then address alphabetically. "Connected" is membership in the
  # report's live connections list — the address book itself only
  # carries timestamps (`stateChange` is epoch ms, not a state name).
  defp sort_known_peers(peers, connections) when is_list(peers) do
    live = MapSet.new(connections)

    Enum.sort_by(peers, fn peer ->
      {if(MapSet.member?(live, peer_id(peer)), do: 0, else: 1), -peer_recency(peer),
       String.downcase(to_string(peer["address"] || ""))}
    end)
  end

  defp sort_known_peers(peers, _connections), do: peers

  defp peer_id(%{"key" => id}) when is_binary(id), do: id
  defp peer_id(%{"address" => "net:" <> _ = addr}), do: shs_id(addr)
  defp peer_id(_peer), do: nil

  defp shs_id(addr) do
    case String.split(addr, "~shs:", parts: 2) do
      [_, key] when byte_size(key) > 0 -> "@" <> key <> ".ed25519"
      _ -> nil
    end
  end

  defp peer_recency(peer) do
    case ts(peer) do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  defp ts(peer) do
    ts_field(peer["stateChange"]) || ts_field(peer["stateChangeAt"]) ||
      ts_field(peer["state_change_at"]) || ts_field(peer["stateChangeTs"]) ||
      ts_field(peer["last_connected_at"]) || ts_field(peer["last_seen_at"]) ||
      ts_field(peer["last_activity_at"]) || ts_field(peer["birth"])
  end

  defp ts_field(nil), do: nil
  defp ts_field(b) when is_integer(b) and b > 0, do: b
  defp ts_field(f) when is_float(f) and f > 0, do: trunc(f)
  defp ts_field(_), do: nil

  defp maybe_persist_peer_meta(state) do
    case state do
      %{net_dirty: true, peer_meta: meta} ->
        _ = HighWire.PeersMeta.save(meta)
        %{state | net_dirty: false}

      _ ->
        state
    end
  end
end
