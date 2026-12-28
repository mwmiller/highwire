defmodule HighWireWeb.TimelineLive do
  @moduledoc """
  The home timeline: a Patchwork/Poncho Wonky-style infinite-scroll feed.

  Every feed tab is a cursor-paginated thread-root view from the engine
  (`Timeline.feed/2`): Public, Private (decrypted), Participating
  (threads we posted into; opt-in via Settings → Notification options)
  and Mentions (threads that name us). Pages arrive newest-activity-first
  and the sentinel fetches the next cursor, so no tab ever runs out; the
  flat window payload keeps arriving live and is merged in as fresh roots,
  so new posts show up without a refresh. Threads preview their latest
  replies and fold votes into like counts. Clicking a post opens the
  post viewer at `/post/:key`. The app opens straight to this feed. The
  Public tab's composer at the top of the feed publishes through the
  engine's `publish` RPC (`Timeline.publish/1`), with local validation
  for blank drafts and an offline engine.
  """

  use HighWireWeb, :live_view
  use Memoize

  require Logger

  alias HighWire.Avatar, as: Ident
  alias HighWire.Blob
  alias HighWire.Contacts
  alias HighWire.CountWords
  alias HighWire.Drafts
  alias HighWire.Markdown
  alias HighWire.SearchIndex
  alias HighWire.SearchQuery
  alias HighWire.SSB.Relations
  alias HighWire.SSB.Sidecar
  alias HighWire.Timeline
  alias HighWireWeb.Components.Avatar
  alias HighWireWeb.Components.Heart
  alias HighWireWeb.Components.Likers
  alias HighWireWeb.Components.Mentions
  alias HighWireWeb.Components.Relationship
  alias HighWireWeb.Components.Shell
  alias HighWireWeb.Live.Tasks
  alias HighWireWeb.MessageText

  import HighWireWeb.Components.Time, only: [age: 1]

  # Patchwork's feed tabs: the three left of the search box, and the
  # Mentions tab right of it. Participating is opt-in — Settings →
  # Notification options, after Patchwork — and hidden by CSS
  # (html[data-participating]) until the pref is on.
  @views [
    {:public, "Public"},
    {:private, "Private"},
    {:participating, "Participating"},
    {:mentions, "Mentions"}
  ]

  # How long "Shuffle" holds the button down waiting for the
  # Suggester. The Timeline gives its ranking 25 tries at 400ms; this
  # ends sooner, so a ranking with nothing new to offer cannot leave
  # the reader staring at a dead button for ten seconds.
  @suggestions_hold_ms 6_000

  @left_views [:public, :private, :participating]
  @right_views [:mentions]

  # markdown image syntax: ![alt](target)
  @image_re ~r/!\[([^\]]*)\]\(([^()\s]+)\)/

  # Reply snippets are memoized; 31 minutes matches the Markdown cache.
  @snippet_ttl_ms 1_860_000

  # How long an engine that is not up yet reads as a normal start before
  # the page says it is not answering. A cold boot takes a few seconds;
  # past this the reader gets a way to act instead of a wait.
  @engine_grace_ms 20_000

  # Backoff for a page the engine failed to return: 1s doubling up to 30s.
  # Long enough not to hammer a restarting engine, short enough that the
  # feed picks itself back up without the reader doing anything.
  @page_retry_ms 1_000
  @page_retry_max_ms 30_000

  @empty_payload %{
    feed: [],
    messages: [],
    like_counts: %{},
    likes_by: %{},
    my_likes: [],
    index: %{},
    follows: [],
    self_id: nil,
    profiles: %{},
    suggestions: []
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(HighWire.PubSub, Timeline.topic())
      Timeline.set_activity(self(), true)
      Process.send_after(self(), :index_tick, 5_000)
    end

    {status, payload} = Timeline.snapshot()

    socket =
      socket
      |> assign(:page_title, "Timeline")
      |> assign(:status, status)
      |> assign_payload(payload)
      |> assign(q: "", expanded: MapSet.new(), view: :public)
      |> assign(contacts_expanded: false)
      |> assign(max_sidebar_contacts: Contacts.subset_size())
      |> assign(compose: "", compose_error: nil)
      |> assign(like_pending: MapSet.new(), like_error: nil)
      |> assign(private_recipients: MapSet.new())
      |> assign(compose_pending: false)
      |> assign(suggestions_pending: false)
      |> assign(mention_suggestions: [])
      |> assign(
        paged: %{},
        page_inflight: MapSet.new(),
        page_retries: %{},
        asked_blobs: MapSet.new()
      )
      # Arrival shimmer: rows the next wave brings that this store
      # never saw. seen_keys is the top-window baseline — it only
      # moves when a real feed payload lands, so status-only
      # broadcasts can't fake a wave.
      |> assign(arrived: MapSet.new(), arrived_timer: nil)
      |> assign(seen_keys: top_keys(Map.get(payload, :feed, [])))
      |> assign(:search_hits, [])
      |> assign(:search_q_kicked, "")
      |> assign(:search_state, :idle)
      |> assign(:search_cache, %{})
      |> assign(:search_cache_order, [])
      |> assign(:index_status, SearchIndex.status())
      |> assign(:draft_loaded, false)
      |> restore_compose()
      |> assign(engine_since: nil, engine_stalled: false)
      |> assign(engine_restarting: false, engine_note: nil)
      |> engine_watch()
      |> maybe_load_page()
      |> merge_paged()

    {:ok, socket}
  end

  # The query and feed tab are page state, so both ride in the URL. A post
  # opens as its own LiveView and unmounts this one; without them, coming
  # back would mount an unfiltered Public feed. Search and tab changes
  # replace the current history entry — both are refinements of this page,
  # not steps of their own — while post opens keep normal history behaviour.
  @impl true
  def handle_params(params, _uri, socket) do
    q = Map.get(params, "q", "")
    view = view_from_param(Map.get(params, "view"))

    socket =
      if connected?(socket) do
        socket
        |> assign(:view, view)
        |> apply_query(q)
        |> maybe_load_page()
        |> merge_paged()
      else
        assign(socket, q: normalize_query(q), view: view)
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({Timeline, :updated, payload}, socket) do
    socket = assign(socket, :status, :ok)

    socket =
      if Map.has_key?(payload, :feed) do
        top = top_keys(payload.feed)
        fresh = MapSet.new(top) |> MapSet.difference(MapSet.new(socket.assigns.seen_keys))

        socket
        |> assign(:seen_keys, top)
        |> mark_arrived(fresh |> Enum.take(6) |> MapSet.new())
      else
        socket
      end

    {:noreply,
     socket |> assign_payload(payload) |> restore_compose() |> maybe_load_page() |> merge_paged()}
  end

  def handle_info(:arrived_clear, socket) do
    {:noreply, assign(socket, arrived: MapSet.new(), arrived_timer: nil)}
  end

  # The other end of the "Shuffle" hold: a payload carries the
  # ranking's answer, and this ends the hold when no answer came at all.
  def handle_info(:suggestions_hold_over, socket) do
    {:noreply, assign(socket, :suggestions_pending, false)}
  end

  # The index reports through its own ETS table, so this is a lookup
  # rather than a GenServer call that could queue behind a backlog
  # flood. Assign only on change — an unchanged tick must not re-render
  # the header.
  def handle_info(:index_tick, socket) do
    status = SearchIndex.status()

    socket =
      if status == socket.assigns.index_status do
        socket
      else
        assign(socket, :index_status, status)
      end

    {:noreply, socket |> engine_watch() |> schedule_index_tick()}
  end

  # A boot that keeps failing is otherwise indistinguishable from one
  # that is nearly done: both read as loading the full feed. The answer
  # is reported once the sidecar has been trying for longer than a start
  # plausibly takes, with the restart beside it.
  def handle_info({:engine_restarted, result}, socket) do
    Logger.info("timeline: engine restart asked for: #{inspect(result)}")

    note =
      case result do
        :ok ->
          nil

        {:error, :disabled} ->
          "The engine is turned off in this configuration."

        {:error, :engine_not_owned} ->
          "The engine belongs to another program; HighWire only connects to it."

        {:error, _reason} ->
          "The engine could not be restarted. Diagnostics names what the store reported."
      end

    {:noreply,
     socket
     |> assign(
       engine_since: nil,
       engine_stalled: false,
       engine_restarting: false,
       engine_note: note
     )
     |> engine_watch()}
  end

  # Cursor pages load off the render path: maybe_load_page/1 plants a
  # shell entry (which merge_paged/1 fills from the window immediately)
  # and the engine's answer — or its absence — lands here.
  def handle_info({:page_loaded, view, resume, page}, socket) do
    entry =
      socket.assigns.paged
      |> Map.get(view, %{rows: [], resume: nil, more: false})
      |> append_page(page.rows)
      |> Map.put(:resume, page.resume)
      |> Map.put(:more, page.more)
      |> Map.put(:loaded?, true)

    socket =
      socket
      |> assign(:page_inflight, MapSet.delete(socket.assigns.page_inflight, {view, resume}))
      |> assign(:page_retries, Map.delete(socket.assigns.page_retries, {view, resume}))
      |> assign(:paged, Map.put(socket.assigns.paged, view, merge_into(view, entry, socket)))

    {:noreply, merge_paged(socket)}
  end

  # A page that never arrived is not the end of the feed. Leave `more` and
  # `resume` exactly as they were so the sentinel stays and the reader can
  # carry on, and try again on a backoff. The retry is not optional: the
  # sentinel only asks for more on an intersection *change*, so a failure
  # while the reader sits at the bottom would otherwise strand them — the
  # feed would look finished and never continue.
  def handle_info({:page_failed, view, resume}, socket) do
    socket =
      socket
      |> assign(:page_inflight, MapSet.delete(socket.assigns.page_inflight, {view, resume}))
      |> schedule_page_retry(view, resume)

    {:noreply, socket}
  end

  def handle_info({:retry_page, view, resume}, socket) do
    # A view the reader has left is not paging anymore; the tab switch
    # re-mounts the sentinel, which fires its own initial observation.
    cond do
      socket.assigns.view != view ->
        {:noreply,
         assign(socket, :page_retries, Map.delete(socket.assigns.page_retries, {view, resume}))}

      MapSet.member?(socket.assigns.page_inflight, {view, resume}) ->
        {:noreply, socket}

      true ->
        case Map.get(socket.assigns.paged, view) do
          %{more: true, resume: ^resume} ->
            {:noreply, request_page(socket, view, resume)}

          # The first page never landed: its shell still stands with no
          # cursor and `loaded?` false, and without this arm the retry
          # would be dropped as "nothing outstanding" — the feed would
          # sit with rows on screen, no sentinel, no end, and no ask.
          %{loaded?: false, resume: ^resume} ->
            {:noreply, request_page(socket, view, resume)}

          # Nothing outstanding for this cursor anymore. Drop the count,
          # or the reader would be told the feed is still loading long
          # after it stopped.
          _ ->
            {:noreply,
             assign(
               socket,
               :page_retries,
               Map.delete(socket.assigns.page_retries, {view, resume})
             )}
        end
    end
  end

  @impl true
  def handle_info({:search_results, q, hits}, socket) do
    qd = socket.assigns.q
    hits = hits || []
    socket = cache_hits(socket, String.downcase(q), hits)

    if q != "" and String.downcase(q) == qd do
      {:noreply, assign(socket, search_hits: hits, search_state: :idle)}
    else
      if qd != "" and qd != socket.assigns.search_q_kicked do
        # What is on screen moved on while this answer was in flight, so
        # the answer belongs to an older query and nothing here may use
        # it. Ask for what is typed now — the kicked marker holds the
        # count to one query in flight, and the answer to this newer ask
        # either lands it or repeats the walk forward.
        {:noreply, kick_search(socket, qd, qd)}
      else
        {:noreply, socket}
      end
    end
  end

  # The publish runs beside the view, so the feed keeps rendering while
  # the engine takes the post. The press has already been shown the box
  # in flight, and this answer is the one that says whether the post
  # went out. The box and the recipients were settled at press time, so
  # a tab switch under a publish cannot change who it goes to.
  def handle_info({:publish_done, private?, result}, socket) do
    socket =
      case result do
        {:ok, _key} ->
          if private? do
            socket
            |> assign(compose: "", compose_error: nil, private_recipients: MapSet.new())
            |> clear_compose()
          else
            socket
            |> assign(compose: "", compose_error: nil)
            |> clear_compose()
          end

        {:error, reason} ->
          assign(socket, compose_error: publish_error(reason))
      end

    {:noreply, assign(socket, compose_pending: false)}
  end

  # The like itself, behind the filled heart, runs beside the view. The
  # heart already shows the state the press asked for; this reply is the
  # one that says whether it took, and a refusal puts the heart back and
  # says so rather than leaving the reader to notice it empty again.
  def handle_info({:like_done, key, result}, socket) do
    socket = update(socket, :like_pending, &MapSet.delete(&1, key))

    case result do
      {:error, reason} ->
        Logger.warning("timeline: like publish failed: #{inspect(reason)}")
        {_status, payload} = Timeline.snapshot()
        {:noreply, socket |> assign_payload(payload) |> assign(:like_error, like_error(reason))}

      _ok ->
        {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # A query goes out with the view marked pending: a fold of the store is
  # not instant, and until the answer lands the view knows nothing yet,
  # so it says it is searching rather than reading as an answer — while
  # the previous query's hits stay up, still the best answer on screen.
  defp kick_search(socket, qtrim, qd) do
    socket = assign(socket, search_q_kicked: qd, search_state: :pending)
    query = qtrim |> SearchQuery.parse() |> named_authors(socket.assigns.profiles)

    case SearchIndex.search(query, qtrim, self()) do
      :ok ->
        socket

      {:error, reason} ->
        # No answer is coming; do not leave the reader waiting on one.
        Logger.warning("timeline: search for #{inspect(qtrim)} did not start: #{inspect(reason)}")

        assign(socket, search_state: :stalled)
    end
  end

  defp schedule_page_retry(socket, view, resume) do
    key = {view, resume}
    attempts = Map.get(socket.assigns.page_retries, key, 0)

    Process.send_after(self(), {:retry_page, view, resume}, page_retry_delay(attempts))
    assign(socket, :page_retries, Map.put(socket.assigns.page_retries, key, attempts + 1))
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket) do
    socket = apply_query(socket, q)
    {:noreply, push_patch(socket, to: timeline_path(socket.assigns.view, q), replace: true)}
  end

  # Composer drafts debounce into the assign; publish trims, validates
  # locally, then calls the engine. A successful publish clears the box —
  # Timeline itself schedules the reload so the post appears without a
  # poll round-trip.
  def handle_event("compose-draft", %{"body" => body} = params, socket) do
    socket = assign(socket, compose: body)

    # The private composer's recipient boxes ride the same change event,
    # so the selection survives the re-render a keystroke triggers.
    socket =
      if socket.assigns.view == :private do
        assign(socket, private_recipients: MapSet.new(Map.get(params, "recipients", [])))
      else
        socket
      end

    {:noreply, save_compose(socket)}
  end

  # The composer's mention popup: the Mentions hook saw a token started
  # with @ or ~ before the caret and sends what follows the sigil. The
  # hook splices the picked feed id into the draft locally (indices stay
  # UTF-16-safe in the browser) and pushes the new body via compose-draft.
  def handle_event("mention-query", %{"q" => q}, socket) when is_binary(q) do
    {:noreply, assign(socket, :mention_suggestions, mention_candidates(socket, q))}
  end

  def handle_event("mention-close", _params, socket) do
    {:noreply, assign(socket, :mention_suggestions, [])}
  end

  # The restart runs off the socket: stopping and freeing the engine waits
  # out its shutdown, and the page keeps answering while it does.
  def handle_event("restart-engine", _params, socket) do
    if socket.assigns.engine_restarting do
      {:noreply, socket}
    else
      view = self()
      Task.start(fn -> send(view, {:engine_restarted, Sidecar.restart()}) end)
      {:noreply, assign(socket, engine_restarting: true, engine_note: nil)}
    end
  end

  def handle_event("publish", %{"body" => body} = params, socket) do
    body = String.trim(body)

    cond do
      body == "" ->
        {:noreply, assign(socket, compose_error: "Nothing to publish.")}

      socket.assigns.status == :disabled ->
        {:noreply,
         assign(socket, compose_error: "Publishing is turned off in this configuration.")}

      not is_binary(socket.assigns.self_id) ->
        {:noreply, assign(socket, compose_error: "Still connecting. Try again in a moment.")}

      socket.assigns.compose_pending ->
        {:noreply, socket}

      true ->
        {:noreply, publish_now(socket, body, Map.get(params, "recipients", []))}
    end
  end

  # The press is answered by the heart filling, and the publish runs
  # beside the view: the pill holds down while it runs, so a second press
  # is a duplicate rather than a second like, and a slow store cannot hold
  # the page. The reply that comes back is the one that says whether it
  # took.
  def handle_event("like", %{"key" => key}, socket) do
    if MapSet.member?(socket.assigns.like_pending, key) do
      {:noreply, socket}
    else
      liked? = key in socket.assigns.my_likes

      socket =
        socket
        |> assign(:like_error, nil)
        |> update(:like_pending, &MapSet.put(&1, key))
        |> assign(Heart.toggle(socket.assigns, key))

      start_like(key, liked?)

      {:noreply, socket}
    end
  end

  # A tab is page state, so it rides in the URL with the query. Switching
  # tabs leaves search: the index spans the whole store, so keeping the
  # active tab selected under global results would imply a filter that is
  # not there. The patch replaces rather than adds a history step, matching
  # how tabs moved before they were addressable.
  def handle_event("view", %{"v" => v}, socket) do
    view = view_from_param(v)

    socket =
      socket
      |> assign(:view, view)
      |> apply_query("")
      |> maybe_load_page()
      |> merge_paged()

    # The search box can hold text that has not reached the server yet, and
    # a focused input keeps its DOM value through a server patch. Clear it
    # here so a tab switch always leaves the search behind.
    socket = push_event(socket, "clear-search", %{})

    {:noreply, push_patch(socket, to: timeline_path(view, ""), replace: true)}
  end

  def handle_event("expand", %{"key" => key}, socket) do
    expanded =
      if MapSet.member?(socket.assigns.expanded, key) do
        MapSet.delete(socket.assigns.expanded, key)
      else
        MapSet.put(socket.assigns.expanded, key)
      end

    {:noreply, assign(socket, expanded: expanded)}
  end

  def handle_event("toggle-contacts", _params, socket) do
    # The collapsed draw is held by HighWire.Contacts, so folding the
    # full list away just re-shows that draw where it stands.
    {:noreply, assign(socket, contacts_expanded: !socket.assigns.contacts_expanded)}
  end

  def handle_event("shuffle-contacts", _params, socket) do
    {:noreply, assign(socket, :sidebar_contacts, Timeline.shuffle_contacts())}
  end

  # Ranking runs in HighWire.Suggester off-process and comes back over
  # the next payload broadcast, so there is no round trip for the click
  # itself to wait in: the press is answered by taking the hold. It
  # ends with the first answer, however long the ranking took, and the
  # timer ends it even when there was nothing new to say.
  def handle_event("refresh-suggestions", _params, socket) do
    if socket.assigns.suggestions_pending do
      {:noreply, socket}
    else
      Timeline.refresh_suggestions()
      Process.send_after(self(), :suggestions_hold_over, @suggestions_hold_ms)

      {:noreply, assign(socket, :suggestions_pending, true)}
    end
  end

  # The post row's OpenPost hook ignores clicks on links/buttons, so a
  # title click lands here: hand the raw message key to the viewer as an
  # url-safe base64 path segment (message keys contain "/").
  def handle_event("open-post", %{"key" => key}, socket) when is_binary(key) do
    {:noreply, push_navigate(socket, to: "/post/" <> Base.url_encode64(key, padding: false))}
  end

  # Both the sentinel and the manual load ask through the same door. One
  # request per cursor: the answer is keyed {view, resume}, so a second
  # press while one is out would strand the first — the press is instead
  # answered by the footer's own control taking the hold ("Loading…",
  # dead under it) until the answer lands.
  def handle_event("load-more", _params, socket) do
    view = socket.assigns.view

    case Map.get(socket.assigns.paged, view) do
      %{more: true, resume: resume} when is_integer(resume) ->
        ask_page(socket, view, resume)

      # The first page never arrived — or its retry is still owed: a
      # feed whose shell stands unloaded is still a feed to ask for, and
      # this is the manual way past a push the browser never delivered.
      %{loaded?: false, resume: resume} ->
        ask_page(socket, view, resume)

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("tab-active", _params, socket) do
    Timeline.set_activity(self(), true)
    {:noreply, socket}
  end

  def handle_event("tab-inactive", _params, socket) do
    Timeline.set_activity(self(), false)
    {:noreply, socket}
  end

  defp view_from_param(v) do
    Enum.find_value(@views, :public, fn {key, _label} ->
      if Atom.to_string(key) == v, do: key
    end)
  end

  defp apply_query(socket, q) do
    qtrim = q |> to_string() |> String.trim()
    qd = String.downcase(qtrim)
    socket = assign(socket, q: qd)

    cond do
      qd == "" ->
        assign(socket, search_hits: [], search_q_kicked: "", search_state: :idle)

      Map.has_key?(socket.assigns.search_cache, qd) ->
        # This query was asked before and the store has not spoken since:
        # the answer it gave is the one to show, without a second fold
        # over the whole index.
        assign(socket,
          search_hits: Map.fetch!(socket.assigns.search_cache, qd),
          search_q_kicked: qd,
          search_state: :idle
        )

      socket.assigns.search_state == :pending or qd == socket.assigns.search_q_kicked ->
        # One query at a time: while an answer is out it holds the kick,
        # and what was typed over it in the meantime is asked for when it
        # lands — an answer for a superseded query asks forward itself.
        # Re-asking the query that was just asked has nothing to add.
        socket

      true ->
        kick_search(socket, qtrim, qd)
    end
  end

  # One answer per query, kept for the queries a reader is likely to walk
  # back through — backspacing, or returning to a query a tab switch
  # cleared. The store moves underneath, so the cache does not outlive a
  # page load; it only spares the fold for a query already answered.
  @search_cache_size 8

  defp cache_hits(socket, qd, hits) do
    order = [qd | Enum.reject(socket.assigns.search_cache_order, &(&1 == qd))]
    {order, dropped} = Enum.split(order, @search_cache_size)

    assign(socket,
      search_cache: socket.assigns.search_cache |> Map.drop(dropped) |> Map.put(qd, hits),
      search_cache_order: order
    )
  end

  defp normalize_query(q), do: q |> to_string() |> String.trim() |> String.downcase()

  defp timeline_path(view, q) do
    q = q |> to_string() |> String.trim()
    params = if view == :public, do: [], else: [view: Atom.to_string(view)]
    params = if q == "", do: params, else: params ++ [q: q]

    case params do
      [] -> "/"
      params -> "/?" <> URI.encode_query(params)
    end
  end

  # The press is answered by the button taking the hold, and the
  # publish waits behind it: the render that goes out now carries
  # "Publishing…" with the button dead under it, so the post is on its
  # way while the rest of the timeline keeps answering. A press the
  # composer can already refuse on its own never leaves the box: the
  # reason is said at once, with no hold in between.
  defp publish_now(socket, body, chosen) do
    private? = socket.assigns.view == :private
    recipients = boxed_recipients(socket, chosen)

    cond do
      private? and recipients == [socket.assigns.self_id] ->
        assign(socket, compose_error: "Choose at least one recipient.")

      error = recipients_error(private?, recipients) ->
        assign(socket, compose_error: publish_error(error))

      true ->
        Tasks.start(self(), &{:publish_done, private?, &1}, fn ->
          publish_for(body, recipients, private?)
        end)

        assign(socket, compose_pending: true)
    end
  end

  # The vote runs beside the view, so the heart stays live while the store
  # takes it.
  defp start_like(key, liked?) do
    Tasks.start(self(), &{:like_done, key, &1}, fn ->
      if liked?, do: Timeline.unlike(key), else: Timeline.like(key)
    end)
  end

  # A private post boxed for more people than a box carries is refused at
  # the press, before anything is sealed: the composer says why and the
  # draft, with its recipients, stays. A public post has no such limit.
  defp recipients_error(false, _recipients), do: nil

  defp recipients_error(true, recipients) do
    case Timeline.private_recipients(recipients) do
      {:ok, _} -> nil
      {:error, reason} -> reason
    end
  end

  defp publish_for(body, recipients, true), do: Timeline.publish_private(body, recipients)
  defp publish_for(body, _recipients, false), do: Timeline.publish(body)

  # A private thread is boxed for the chosen follows plus self, so the
  # author can read back what they wrote. No choice means nothing to send
  # to — the box needs at least one recipient that is not us.
  defp boxed_recipients(socket, chosen) do
    chosen
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Kernel.++([socket.assigns.self_id])
    |> Enum.uniq()
  end

  # The mention popup's candidates: follows first (already sorted as
  # the sidebar's names), then anyone whose profile the window carries.
  # A bare @ or ~ lists them all; matches run display name first, then
  # the id itself so a typed short id lands too. Capped so the popup
  # never becomes a second feed.
  defp mention_candidates(socket, q) do
    profiles = Map.get(socket.assigns, :profiles, %{})
    follows = Map.get(socket.assigns, :all_contacts, [])

    Mentions.candidates(q, follows ++ Map.keys(profiles), &Ident.display_name(&1, profiles))
  end

  # Deliberately not stored or cancelled: one ETS lookup every 5s is
  # cheaper than the bookkeeping, and the chip should stay fresh even
  # while another tab is in front. 5 — prime, so it never lands with the
  # 7s network tick; the read is a local cache check, not engine work.
  defp schedule_index_tick(socket) do
    Process.send_after(self(), :index_tick, 5_000)
    socket
  end

  # The active tab's first page: fetched once the engine reports :ok,
  # kept per view so switching back restores the loaded rows. The engine's
  # flat window rides along, so follow/about events are in the tab from
  # first paint and after a view switch.
  # The cursor page loads off the render path. Until it arrives the tab
  # renders from a shell entry, which merge_paged/1 fills with window
  # rows right away — mount and tab switches never wait on the engine.
  defp maybe_load_page(
         %{assigns: %{status: status, view: view, paged: paged, page_inflight: inflight}} = socket
       ) do
    cond do
      not connected?(socket) ->
        socket

      status != :ok ->
        # Plant an empty page shell so the window rows already in hand —
        # the last session's cached first screen — merge into the tab
        # while the engine connection finishes. The engine page itself
        # is asked for once the timeline reports :ok.
        if Map.has_key?(paged, view) do
          socket
        else
          shell = %{rows: [], resume: nil, more: false, loaded?: false}
          assign(socket, :paged, Map.put(paged, view, shell))
        end

      MapSet.member?(inflight, {view, nil}) ->
        socket

      true ->
        case Map.fetch(paged, view) do
          {:ok, %{loaded?: true}} ->
            socket

          {:ok, _shell} ->
            request_page(socket, view, nil)

          :error ->
            shell = %{rows: [], resume: nil, more: false, loaded?: false}

            socket
            |> assign(:paged, Map.put(paged, view, shell))
            |> request_page(view, nil)
        end
    end
  end

  # Every request gets an answer. The feed call itself translates the
  # engine's refusals, but a raise the public wrapper does not catch
  # would leave the cursor in `page_inflight` forever — the tail would
  # sit on "Loading more…" with nothing outstanding and no way to ask
  # again. The catch turns that into the failure path, which retries and
  # says so.
  defp request_page(socket, view, resume) do
    owner = self()

    spawn(fn ->
      message =
        try do
          case Timeline.feed(view, resume) do
            {:ok, page} -> {:page_loaded, view, resume, page}
            {:error, _reason} -> {:page_failed, view, resume}
          end
        catch
          _kind, _reason -> {:page_failed, view, resume}
        end

      send(owner, message)
    end)

    assign(socket, :page_inflight, MapSet.put(socket.assigns.page_inflight, {view, resume}))
  end

  defp ask_page(socket, view, resume) do
    if MapSet.member?(socket.assigns.page_inflight, {view, resume}) do
      {:noreply, socket}
    else
      {:noreply, request_page(socket, view, resume)}
    end
  end

  # Cursor pages append at the tail, deduped in favour of the page row:
  # a quiet feed carries the same root in the window's rows too, and the
  # roots view has the true reply rollup and the newest replies.
  # Page rows are tagged: they are the reader's scroll into the past and
  # merge_into carries them whole instead of re-trimming them against the
  # window's cap.
  defp append_page(%{rows: rows} = entry, page_rows) do
    page_rows = Enum.map(page_rows, &Map.put(&1, :paged, true))

    merged =
      (rows ++ page_rows)
      |> Enum.reverse()
      |> Enum.uniq_by(&row_uid/1)
      |> Enum.reverse()

    %{entry | rows: merged}
  end

  # Fresh rows from the engine's flat window merge into every loaded tab
  # within that tab's scope, then the list re-sorts by activity so
  # follows and abouts sit in chronological context among the paged
  # threads. Like totals re-annotate on the way past — a cursor page can
  # arrive carrying counts from an earlier payload.
  defp merge_paged(socket) do
    paged =
      Map.new(socket.assigns.paged, fn {view, entry} ->
        {view, merge_into(view, entry, socket)}
      end)

    socket
    |> assign(paged: paged)
    |> request_missing_profiles()
    |> request_missing_blobs()
  end

  # Cursor-page rows sit outside the window the Timeline wants blobs
  # for, so the bodies they show ask for their own blob refs. Each ref
  # is asked once for this view, so refreshes do not ask again while the
  # bytes are on their way. The engine keeps each want; this set lives
  # only in the view.
  defp request_missing_blobs(socket) do
    refs =
      socket.assigns.paged
      |> Map.values()
      |> Enum.flat_map(&Map.get(&1, :rows, []))
      |> Enum.filter(&Map.get(&1, :paged, false))
      |> Enum.flat_map(fn row ->
        [text(row.msg) | Enum.map(Map.get(row, :recent, []), &text/1)]
      end)
      |> Enum.flat_map(&Blob.refs_in/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(socket.assigns.asked_blobs, &1))

    if refs == [] do
      socket
    else
      Timeline.want_blobs(refs)
      assign(socket, :asked_blobs, MapSet.union(socket.assigns.asked_blobs, MapSet.new(refs)))
    end
  end

  # Cursor pages, chips, likers and the rail's suggestions land outside
  # the window payload's profile coverage, so whatever the rows now
  # render that no payload ever shipped a profile for goes back to the
  # Timeline as an ensure. Without this the older you page, the more
  # rows sit on identicons — and a suggestion never helps: its feed is
  # not followed and not in the window, so no finalize sees it until
  # some other traffic finalizes, which the reload heartbeat only
  # guarantees eventually.
  defp request_missing_profiles(socket) do
    known = Map.get(socket.assigns, :profiles, %{})
    likes_by = Map.get(socket.assigns, :likes_by, %{})
    suggestions = Map.get(socket.assigns, :suggestions, [])

    missing =
      socket.assigns.paged
      |> Map.values()
      |> Enum.flat_map(&Map.get(&1, :rows, []))
      |> Enum.flat_map(&row_profile_ids(&1, likes_by))
      |> Enum.concat(rail_ids(suggestions))
      |> Enum.reject(&Map.has_key?(known, &1))
      |> Enum.uniq()

    if missing != [] do
      Timeline.ensure_profiles(missing)
    end

    socket
  end

  defp row_profile_ids(row, likes_by) do
    likers = Map.get(likes_by, like_target(row), [])

    [author_of(row.msg), Map.get(row, :participants, []), contact_people(row), likers]
    |> List.flatten()
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "@")))
  end

  # The rail's subject, ranked off-process: rows dropped without a
  # usable id are already gone, so what is left is exactly who the
  # suggestion links are about.
  defp rail_ids(suggestions) when is_list(suggestions) do
    for s <- suggestions, is_binary(s["id"]), do: s["id"]
  end

  # Everyone on screen, and how the reader stands with each of them. One
  # read of the store's incoming edges answers the whole set, so a byline
  # costs a map lookup rather than a question to the store. Rows, the
  # rail and search hits all draw from this set; anything outside it is a
  # stranger to the reader until the next pass puts them in it.
  defp relationships(assigns, rows) do
    ids =
      rows
      |> Enum.flat_map(&row_profile_ids(&1, assigns.likes_by))
      |> Enum.concat(assigns.all_contacts)
      |> Enum.concat(rail_ids(assigns.suggestions))
      |> Enum.concat(Enum.map(assigns.search_hits, & &1.author))
      |> Enum.concat([assigns.self_id])
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    Relations.standings(ids,
      self_id: assigns.self_id,
      follows: assigns.all_contacts,
      blocked: assigns.blocked
    )
  end

  defp standing(ctx, id), do: Map.get(Map.get(ctx, :relationships, %{}), id)

  # Everyone a contact row is about — the lists are the row's action
  # (:followed, :blocked, :unfollowed, :unblocked), so all of them must
  # be collected for profiles and search alike.
  defp contact_people(row) do
    Map.get(row, :followed, []) ++
      Map.get(row, :blocked, []) ++
      Map.get(row, :unfollowed, []) ++ Map.get(row, :unblocked, [])
  end

  # Private rows come from the decrypted feed; the public window never
  # carries boxed messages, so there is nothing to merge in.
  defp merge_into(:private, entry, _socket), do: entry

  # Cap on the rows a single tab's window contributes. The window's
  # flat feed can build hundreds of rows (its whole job is surfacing
  # activity the roots view hasn't indexed yet), and merge_into
  # prepends them to the cursor pages — left uncapped that paints a
  # wall of rows on first load. It bounds the window only: the cursor
  # pages are the reader's way into the past and are never dropped.
  # Losing the tail loses only the stalest window rows; a row whose
  # root is in a cursor page survives the dedupe via that page.
  @max_tab_rows 30

  defp merge_into(view, entry, socket) do
    self_id = socket.assigns.self_id
    blocked = MapSet.new(Map.get(socket.assigns, :blocked, []))

    feed = socket.assigns.feed
    anchors = anchored_keys(feed)

    {fresh_contacts, fresh_rows} =
      feed
      |> Enum.filter(&contributes?(view, &1, self_id, anchors))
      |> Enum.reject(&blocked_author?(&1, blocked))
      |> Enum.split_with(&(&1.kind == :contact))

    # A follow row's message key changes with every new follow, so its
    # identity is the author: the fresh row replaces the loaded one.
    contact_authors = MapSet.new(fresh_contacts, &author_of(&1.msg))

    {entry_contacts, entry_rest} =
      entry.rows
      |> Enum.reject(&blocked_author?(&1, blocked))
      |> Enum.split_with(&(&1.kind == :contact))

    kept_contacts =
      Enum.reject(entry_contacts, &MapSet.member?(contact_authors, author_of(&1.msg)))

    # A fresh row for an already-loaded thread raises that row's activity
    # in place instead of being discarded — a new reply must move the
    # thread up. Raise-only: the window slice slides (a reply ages out),
    # and a lower activity must never sink a row that already earned its
    # position. The loaded row keeps its content: a cursor page carries
    # the true reply rollup the window can't see.
    known = MapSet.new(entry_rest, &row_uid/1)
    fresh_by_uid = Map.new(fresh_rows, &{row_uid(&1), &1})

    entry_rest =
      Enum.map(entry_rest, fn loaded ->
        case Map.fetch(fresh_by_uid, row_uid(loaded)) do
          {:ok, fresh} -> raise_activity(fresh, loaded)
          :error -> loaded
        end
      end)

    added = Enum.reject(fresh_rows, &MapSet.member?(known, row_uid(&1)))

    # The cap bounds the window's contribution, not the accumulated
    # list: the window is the only source of "too much, too soon", and
    # paging deeper is exactly what the reader asked for. Trimming the
    # union instead pinned the tab at the cap — every cursor page was
    # older than the 120 newest window rows, so it arrived and was
    # sorted straight back off the bottom.
    #
    # Page rows (tagged by append_page) are therefore carried whole.
    # Everything else is a window row, either fresh or carried from the
    # last merge; the trimmed tail comes back through `added` next time
    # and loses the same sort, so the cap is idempotent.
    {paged_rows, window_carried} = Enum.split_with(entry_rest, &Map.get(&1, :paged, false))

    window_rows =
      (added ++ window_carried ++ fresh_contacts ++ kept_contacts)
      |> Enum.sort_by(& &1.activity, :desc)
      |> Enum.take(@max_tab_rows)

    # Scope after the collapse, not before: a thread the reader is in can
    # reach the tab as a head row that does not say so, beside the replies
    # that do, and merging is what makes the head row the tab's row.
    rows =
      (window_rows ++ paged_rows)
      |> annotate_likes(socket.assigns.like_counts)
      |> Enum.sort_by(& &1.activity, :desc)
      |> collapse_threads(socket.assigns.messages)
      |> Enum.filter(&in_scope?(view, &1, self_id))

    %{entry | rows: rows}
  end

  # A window row's activity raised above the loaded row's: adopt the
  # newer activity (so the sort moves it up) and the window's reply
  # previews (they include the reply that caused the bump), while the
  # loaded row keeps its identity and its engine-true reply count —
  # the window only counts replies its slice happened to see.
  defp raise_activity(fresh, loaded) do
    if fresh.activity > loaded.activity do
      %{
        loaded
        | activity: fresh.activity,
          recent: fresh.recent,
          replies: max(loaded.replies, fresh.replies)
      }
    else
      loaded
    end
  end

  @doc false
  def max_tab_rows, do: @max_tab_rows

  # Exponential backoff, capped, for retrying a page the engine failed to
  # return. The exponent is clamped too: past a handful of attempts the
  # delay is pinned at the cap anyway, and the counter keeps climbing for
  # as long as the engine is out.
  #
  # Exposed for the test: the retry itself is a timer, which is awkward to
  # assert directly.
  @doc false
  def page_retry_delay(attempts) when is_integer(attempts) and attempts >= 0 do
    min(@page_retry_ms * Integer.pow(2, min(attempts, 5)), @page_retry_max_ms)
  end

  # Whether the reader's tab has a page outstanding — requested, or
  # waiting out the backoff before it is requested again. Both sets are
  # keyed {view, resume} and a switch of tab strands neither: the count
  # for an abandoned view is dropped when its timer next fires.
  #
  # The initial fill (resume nil, kicked on mount) is not "more": the
  # window's rows are already on screen and the page is a background
  # top-up, so it must not flash a loading bar over a feed the reader is
  # already reading. Only a page past that first one, or a retry of it,
  # counts.
  defp pending_more?(pending, view) do
    Enum.any?(pending, fn
      {pending_view, resume} when pending_view == view and is_integer(resume) -> true
      _ -> false
    end)
  end

  # Thread identity is the root key — a window row whose root never
  # reached the window still carries it, while a cursor row IS the root.
  defp row_uid(%{kind: :contact} = row) do
    action = Map.get(row, :contact_action, :followed)
    author = author_of(row.msg)
    key = row.msg["key"]

    case {author, key} do
      {a, k} when is_binary(a) and is_binary(k) -> k <> ":" <> to_string(action) <> ":" <> a
      {_, k} when is_binary(k) -> k <> ":" <> to_string(action)
      _ -> nil
    end
  end

  defp row_uid(%{root_key: root}) when is_binary(root), do: root
  defp row_uid(%{msg: msg}), do: msg["key"]

  # One row per author per contact direction per spate — a follow and a
  # block by the same author are two rows, and a spate that cooled off
  # before the next one is its own line. The anchor message keys it: the
  # row moves while its spate is live, then freezes when the cooloff ends.
  defp contact_uid(row),
    do: {:contact, author_of(row.msg), Map.get(row, :contact_action, :followed), row.msg["key"]}

  # One conversation can reach the tab as two rows: the feed groups the
  # replies that name an intermediate parent under that parent, while the
  # head arrives as a row of its own. Both name the same message at the top
  # of the chain, so the tab shows one row for the thread and folds in what
  # the others knew — a reply preview or a raised activity is an update the
  # reader has already been shown, and the collapse must not take it back.
  defp collapse_threads(rows, messages) do
    by_key =
      messages
      |> Map.new(fn msg -> {msg["key"], msg} end)
      |> Map.merge(Map.new(rows, fn row -> {row.msg["key"], row.msg} end))

    # A contact row's anchor message, with the row it belongs to: a reply
    # to that anchor is the same conversation, not a row of its own beside
    # it, and the engine's roots view heads a thread there while the window
    # feed seats the reply alone.
    contact_anchors =
      for %{kind: :contact} = row <- rows, into: %{} do
        {row.msg["key"], contact_uid(row)}
      end

    # The heads the rows themselves name. A walk over the window may only
    # move a row onto one of these; anything else would invent a head the
    # feed never drew a row for. A contact row names no head, so it claims
    # the message it stands on: a reply under that anchor belongs to it.
    claimed =
      rows
      |> Enum.map(fn
        %{kind: :contact} = row -> row.msg["key"]
        row -> Map.get(row, :root_key)
      end)
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    rows
    |> Enum.group_by(fn
      %{kind: :contact} = row ->
        {:contact, contact_uid(row)}

      row ->
        id = thread_row_id(row, by_key, claimed)

        case Map.get(contact_anchors, id) do
          nil -> {:thread, id}
          uid -> {:contact, uid}
        end
    end)
    |> Enum.map(fn {_id, group} -> merge_thread(group) end)
    |> Enum.sort_by(& &1.activity, :desc)
  end

  # The conversation a row belongs to. A feed row carries the head the fold
  # resolved for it, with the thread graph, and that answer stands: walking
  # the window again can only be worse informed — the payload's messages
  # drop `branch`, and a parent that has aged out cannot be followed — so
  # the walk would name an intermediate parent and split the row off its
  # conversation. It still earns its keep the other way: when a row built
  # from an older, smaller window can now be walked to a head another row
  # already claims, the two are one conversation and must collapse.
  defp thread_row_id(row, by_key, claimed) do
    root = Map.get(row, :root_key)
    walk = Timeline.thread_root(row.msg, by_key)
    parent = Timeline.parent_key(row.msg)

    cond do
      is_binary(walk) and MapSet.member?(claimed, walk) ->
        walk

      is_binary(root) ->
        root

      # The feed leaves a reply to a contact, an about or a vote standing
      # alone — nothing hangs a conversation from those — while the engine's
      # roots view heads a thread at that same message and previews the
      # reply. The parent is claimed by none of the rows? Then the reply is
      # its own row. Claimed by one? It is that row's reply drawn twice, and
      # the two are one conversation.
      is_binary(parent) and MapSet.member?(claimed, parent) ->
        parent

      true ->
        walk || row_uid(row)
    end
  end

  defp merge_thread([row]), do: row

  defp merge_thread(rows) do
    # The contact row is the one to draw when the conversation it anchors
    # has replies: it names the change, and for a spate everyone it touched,
    # while the rollup and previews ride along. Otherwise the row that names
    # the head is drawn: it carries the message at the top of the thread, and
    # the others are its replies seen alone.
    base =
      Enum.find(rows, &(&1.kind == :contact)) ||
        Enum.max_by(rows, fn row ->
          {Map.get(row, :rooted?, false), Map.get(row, :replies) || 0, row.activity}
        end)

    # Every row here is the same conversation, so what any of them knew is
    # true of the one row: the highest count, the raised activity, the
    # previews, and the reader's own part in it. `paged` rides along too —
    # a row that came from a page stays one, or the window cap would trim
    # away a page the reader asked for. Map.merge, not an update: post rows
    # do not all carry an edited_by.
    Map.merge(base, %{
      activity: Enum.max(Enum.map(rows, & &1.activity)),
      replies: rows |> Enum.map(&(Map.get(&1, :replies) || 0)) |> Enum.max(),
      recent: merge_recent(base, rows),
      participants: rows |> Enum.flat_map(&Map.get(&1, :participants, [])) |> Enum.uniq(),
      mentioned?: Enum.any?(rows, &Map.get(&1, :mentioned?, false)),
      self?: Enum.any?(rows, &Map.get(&1, :self?, false)),
      edited_by: rows |> Enum.flat_map(&Map.get(&1, :edited_by, [])) |> Enum.uniq(),
      paged: Enum.any?(rows, &Map.get(&1, :paged, false))
    })
  end

  # The newest previews across the collapsed rows, so a reply only one of
  # them carried still greets the thread. A row that came in as a lone reply
  # holds it as its own message, not as a preview, so those messages join the
  # previews: the collapse keeps a reply's count, and must keep its words.
  # The order is the rows' own: sorting by either stamp alone reads wrong —
  # a skewed claim would preview as newest, and an old claim that just
  # arrived would preview as older than a reply that arrived before it.
  defp merge_recent(base, rows) do
    own = for row <- rows, row.msg["key"] != base.msg["key"], do: row.msg

    (Enum.flat_map(rows, &Map.get(&1, :recent, [])) ++ own)
    |> Enum.uniq_by(& &1["key"])
    |> Enum.sort_by(&Timeline.bump_ts/1, :desc)
    |> Enum.take(3)
  end

  # DOM identity for a feed row. LiveView patches repeated children by
  # id, so a positional post-<idx> id detaches from its message the
  # moment the feed reorders and leaves the old row in the document.
  # Encode the uid rather than interpolating it: keys are base64 with
  # / and = in them, and an id has to survive being used as a selector.
  defp dom_id(prefix, %{kind: :contact} = row) do
    action = Map.get(row, :contact_action, :followed)
    author = author_of(row.msg)
    key = row.msg["key"]

    case {author, key} do
      {a, k} when is_binary(a) and is_binary(k) ->
        id = :erlang.phash2({:contact, a, action, k})
        prefix <> "c-" <> Integer.to_string(id)

      {_, k} when is_binary(k) ->
        prefix <> Base.url_encode64(k, padding: false) <> "-" <> to_string(action)

      _ ->
        prefix <> "anon-" <> Integer.to_string(:erlang.phash2(row))
    end
  end

  defp dom_id(prefix, row) do
    case row_uid(row) do
      uid when is_binary(uid) -> prefix <> Base.url_encode64(uid, padding: false)
      nil -> prefix <> "anon-" <> Integer.to_string(:erlang.phash2(row))
    end
  end

  # A search hit opens the way a feed row does: through the OpenPost
  # hook, whose click handler steps aside for links. A phx-click on the
  # row would fire for a click on the byline too — the profile link and
  # the row would race for the same click, and only one of them can win.
  # Hooks need a DOM id of their own; only a message key can carry one.
  defp hit_hook(key) when is_binary(key), do: "OpenPost"
  defp hit_hook(_key), do: nil

  defp open_post_label(""), do: "Open post"
  defp open_post_label(name), do: "Open post by " <> name

  defp hit_dom_id(key) when is_binary(key),
    do: "hit-" <> Base.url_encode64(key, padding: false)

  defp hit_dom_id(_key), do: nil

  # -- arrival shimmer ----------------------------------------------------

  # The identity of the top of the feed — what a wave can change.
  defp top_keys(feed) when is_list(feed), do: feed |> Enum.take(8) |> Enum.map(&row_uid/1)
  defp top_keys(_), do: []

  # Always swap in the new set (an empty one retires a glow still
  # playing); only a real wave bumps the pulse and arms the timer.
  defp mark_arrived(socket, arrived) do
    socket = assign(socket, :arrived, arrived)

    if MapSet.size(arrived) > 0 do
      socket |> bump_gossip() |> clear_arrived_later()
    else
      socket
    end
  end

  defp bump_gossip(socket) do
    case socket.assigns do
      %{gossip: %{pulse: pulse} = gossip} ->
        assign(socket, :gossip, %{gossip | pulse: pulse + 1})

      _ ->
        socket
    end
  end

  defp clear_arrived_later(socket) do
    if socket.assigns.arrived_timer, do: Process.cancel_timer(socket.assigns.arrived_timer)
    assign(socket, :arrived_timer, Process.send_after(self(), :arrived_clear, 1_800))
  end

  defp annotate_likes(rows, like_counts) when is_map(like_counts) do
    Enum.map(rows, fn row ->
      key = row_uid(row)

      case like_counts do
        %{^key => n} when is_integer(n) -> %{row | likes: n}
        _ -> row
      end
    end)
  end

  # The window reaches the Public tab whole (threads, follows, abouts);
  # the other tabs keep the thread-only predicates below, whose guards
  # reject contact/other rows themselves. Private follows merge_into's
  # rule: the public window never carries boxed messages, so a private
  # search draws on loaded pages alone.
  # A thread or post row contributes whole, whatever view is showing: a
  # conversation the reader is in arrives as a head row that carries no
  # sign of them plus the replies that do, and the collapsed row is scoped
  # once, after. Contact rows and the rest are scoped as before.
  defp contributes?(:participating, %{kind: kind}, _self_id, _anchors)
       when kind in [:thread, :post],
       do: true

  defp contributes?(:mentions, %{kind: kind}, _self_id, _anchors) when kind in [:thread, :post],
    do: true

  # A contact row earns its way into those two views only as the anchor of
  # a row they keep: the collapse draws a reply to a follow change on the
  # contact row, and scoping the contact out before the fold would take
  # the reply with it. The merged row is scoped once, after.
  defp contributes?(view, %{kind: :contact} = row, _self_id, anchors)
       when view in [:participating, :mentions],
       do: MapSet.member?(anchors, row.msg["key"])

  defp contributes?(view, row, self_id, _anchors), do: in_scope?(view, row, self_id)

  # The messages this window hangs conversations from: a row names its head
  # in root_key, and a reply drawn alone names its parent. A contact row
  # whose message is here is one of those anchors.
  defp anchored_keys(feed) do
    for %{kind: kind} = row <- feed,
        kind in [:thread, :post],
        key <- [Map.get(row, :root_key), Timeline.parent_key(row.msg)],
        is_binary(key),
        into: MapSet.new(),
        do: key
  end

  defp in_scope?(:public, row, _self_id), do: row.kind in [:thread, :post, :contact, :other]
  defp in_scope?(:private, _row, _self_id), do: false
  defp in_scope?(:participating, row, _self_id), do: participating?(row)
  defp in_scope?(:mentions, row, _self_id), do: mention_match?(row)

  defp engine_watch(socket) do
    if Sidecar.status() in [:ready, :disabled] do
      assign(socket, engine_since: nil, engine_stalled: false)
    else
      now = System.monotonic_time(:millisecond)
      since = socket.assigns.engine_since || now

      assign(socket, engine_since: since, engine_stalled: now - since >= @engine_grace_ms)
    end
  end

  # The box comes back the way the reader left it. A draft belongs to the
  # identity that typed it, so it is fetched once — on the first payload
  # that names the identity — and not again when later payloads land.
  defp restore_compose(socket) do
    if socket.assigns.draft_loaded or not is_binary(socket.assigns.self_id) do
      socket
    else
      socket
      |> assign(:draft_loaded, true)
      |> put_compose(Drafts.get(socket.assigns.self_id, Drafts.compose_key()))
    end
  end

  defp put_compose(socket, %{"body" => body} = draft) when is_binary(body) do
    recipients = draft |> Map.get("recipients", []) |> List.wrap() |> MapSet.new()
    assign(socket, compose: body, private_recipients: recipients)
  end

  defp put_compose(socket, _draft), do: socket

  defp save_compose(socket) do
    if is_binary(socket.assigns.self_id) do
      Drafts.put(socket.assigns.self_id, Drafts.compose_key(), %{
        "body" => socket.assigns.compose,
        "recipients" => Enum.sort(socket.assigns.private_recipients)
      })
    end

    socket
  end

  defp clear_compose(socket) do
    if is_binary(socket.assigns.self_id) do
      Drafts.clear(socket.assigns.self_id, Drafts.compose_key())
    end

    socket
  end

  defp publish_error(:offline), do: "Not connected yet. Try again in a moment."

  defp publish_error({:second_writer, path}),
    do:
      "Another client is still writing this feed from #{path}. Close it, or move that store aside, before publishing."

  defp publish_error({:too_many_recipients, count, limit}),
    do: "A private message reaches #{limit} people; this one has #{count}. Nothing was sent."

  # An engine refusal on a post says what stopped it, in the same words
  # the reply and like paths use. Any other reason keeps the engine's own
  # words rather than a sentence that says nothing.
  defp publish_error(%{"message" => message}) when is_binary(message), do: publish_error(message)
  defp publish_error(reason) when is_binary(reason), do: Timeline.refusal_note(:post, reason)

  # The task stopped before the store answered, so the post may have gone
  # out. The timeline says what landed, not this note.
  defp publish_error({:crashed, _reason}) do
    "The publish did not finish. Your post may still go out. Look at the timeline before you post it again."
  end

  defp publish_error(_reason), do: "Publish failed."

  # A like the engine refused is the one action on this page that undoes
  # itself, so it names what happened rather than leaving the reader to
  # work it out from a heart that emptied again.
  defp like_error(:offline),
    do: "That like didn't go through: not connected yet. Try again in a moment."

  defp like_error({:second_writer, path}),
    do: "That like didn't go through: another client is still writing this feed from #{path}."

  # A vote the engine refused says what stopped it, in the same words the
  # reply path uses.
  defp like_error(%{"message" => message}) when is_binary(message), do: like_error(message)
  defp like_error(message) when is_binary(message), do: Timeline.refusal_note(:like, message)

  defp like_error(_reason), do: "That like didn't go through. Try again."
  # The tail of the feed reads four ways: a page on its way back, more
  # rows still to ask for, a page that failed to come back — which says
  # so and offers the ask by hand — or the true end. A reader used to
  # have to guess between them — an invisible load and the end of
  # history looked identical. All of them require rows on screen, so an
  # empty feed keeps its own message and a feed that has not landed a
  # page yet claims nothing about how far back it goes.
  #
  # Search adds a second question: whose hits are the results? When the
  # index is caught up it is the whole truth, so its hits stand alone.
  # While it is still building (or absent), the loaded-row filter runs
  # alongside, so a search never comes up emptier than the feed on
  # screen.
  #
  # And a third: has the index answered at all? A query in flight is not
  # a result, so an empty screen while one is out says it is searching
  # rather than reading as "nothing matches".
  defp ui_state(assigns, page, rows) do
    store_results? = assigns.q != "" and assigns.index_status == :live
    local_rows? = not store_results?

    finished? = finished_rows?(assigns, page, rows)

    # The page the reader would ask for next: the shell's nil cursor
    # while the first fill is outstanding, the last page's cursor after
    # it. A failure counts only when it belongs to THAT page — a stale
    # attempt from a page already superseded must not hang a failure
    # line under a feed that is paging fine.
    next = {assigns.view, Map.get(page, :resume)}
    failed? = load_failed?(assigns, rows, finished?, next)
    pending? = MapSet.member?(assigns.page_inflight, next)

    %{
      loading?: loading_rows?(assigns, rows) and not finished? and not failed?,
      finished?: finished?,
      load_failed?: failed?,
      load_more?:
        rows != [] and assigns.q == "" and not finished? and
          (Map.get(page, :more, false) or failed?),
      load_more_pending?: pending?,
      load_more_label: load_more_label(pending?, failed?),
      local_rows?: local_rows?,
      empty_search?: empty_search?(assigns, rows, local_rows?)
    }
  end

  # A page failure is recognized under the rows it left behind: the line
  # says the load did not land, and the control beside it asks again.
  # The backoff keeps retrying on its own — the button is for the reader
  # who is watching, and for a push the browser never delivered at all:
  # a JS failure leaves no server signal, so the manual load stands
  # whenever there is more to ask for. Rows gate the line as they gate
  # the end — an empty feed keeps its own message rather than claiming
  # failure over silence.
  defp load_failed?(assigns, rows, finished?, next) do
    rows != [] and assigns.q == "" and not finished? and
      Map.has_key?(assigns.page_retries, next)
  end

  # The manual load reads from its own state: a press is answered with a
  # hold, a failure with the ask again, and the rest of the time with the
  # plain offer.
  @doc false
  def load_more_label(pending?, failed?) do
    cond do
      pending? -> "Loading…"
      failed? -> "Try again"
      true -> "Load more"
    end
  end

  defp loading_rows?(assigns, rows) do
    rows != [] and assigns.q == "" and
      (pending_more?(assigns.page_inflight, assigns.view) or
         pending_more?(assigns.page_retries, assigns.view))
  end

  defp finished_rows?(assigns, page, rows) do
    rows != [] and not page.more and Map.get(page, :loaded?, false) and assigns.q == ""
  end

  defp empty_search?(assigns, rows, local_rows?) do
    assigns.status == :ok and assigns.q != "" and assigns.search_state == :idle and
      assigns.search_hits == [] and (not local_rows? or rows == [])
  end

  @impl true
  def render(assigns) do
    page = Map.get(assigns.paged, assigns.view, %{rows: [], more: false})
    rows = search_rows(assigns, page.rows)

    # The hits come from the whole store, so they know nothing of the
    # block list or of what the window already shows. Drop both here:
    # a blocked feed is not the reader's to read, and a post already on
    # screen as a row does not need a second entry under the results.
    assigns = assign(assigns, search_hits: visible_hits(assigns, rows))
    ui = ui_state(assigns, page, rows)
    relationships = relationships(assigns, rows)

    assigns =
      assign(assigns,
        rows: rows,
        views: @views,
        left_views: Enum.filter(@views, fn {v, _} -> v in @left_views end),
        right_views: Enum.filter(@views, fn {v, _} -> v in @right_views end),
        relationships: relationships,
        more: page.more,
        loading?: ui.loading?,
        finished?: ui.finished?,
        load_failed?: ui.load_failed?,
        load_more?: ui.load_more?,
        load_more_pending?: ui.load_more_pending?,
        load_more_label: ui.load_more_label,
        local_rows?: ui.local_rows?,
        empty_search?: ui.empty_search?,
        as: %{
          expanded: assigns.expanded,
          index: assigns.index,
          profiles: assigns.profiles,
          rev: assigns.blob_rev,
          my_likes: assigns.my_likes,
          likes_by: assigns.likes_by,
          like_pending: assigns.like_pending,
          relationships: relationships
        }
      )

    ~H"""
    <Shell.app id="timeline-root" phx-hook="TabActivity" gossip={@gossip}>
      <:rail>
        <h1 class="sr-only">Timeline</h1>

        <div class="flex items-center justify-between px-4 pb-1 pt-5">
          <span class="text-[11px] uppercase tracking-wider text-faint">Contacts</span>
          <button
            :if={length(@all_contacts) > @max_sidebar_contacts}
            type="button"
            phx-click="toggle-contacts"
            title={if @contacts_expanded, do: "Show fewer contacts", else: "Show all contacts"}
            aria-label={if @contacts_expanded, do: "Show fewer contacts", else: "Show all contacts"}
            class="text-[11px] text-faint transition hover:text-paper"
          >
            {if @contacts_expanded, do: "Fewer", else: "All"}
          </button>
        </div>
        <div class="pb-4">
          <p :if={@sidebar_contacts == []} class="px-4 py-1 text-xs italic text-faint">
            No contacts yet. Open a profile to follow someone.
          </p>
          <.link
            :for={c <- if(@contacts_expanded, do: @all_contacts, else: @sidebar_contacts)}
            navigate={profile_href(c)}
            class="flex items-center gap-2 px-4 py-1 text-xs text-muted hover:bg-raised hover:text-paper"
          >
            <Avatar.avatar
              id={c}
              size={16}
              image={image_of(c, @profiles)}
              rev={@blob_rev}
            />
            <span class="min-w-0 truncate">{Ident.display_name(c, @profiles)}</span>
            <Relationship.badge standing={Map.get(@relationships, c)} class="ml-auto" />
          </.link>
          <button
            :if={@all_contacts != []}
            type="button"
            phx-click="shuffle-contacts"
            title="Pick a new set of contacts"
            aria-label="Pick a new set of contacts"
            class="w-full px-4 py-1 text-left text-[11px] text-faint transition hover:bg-raised hover:text-paper"
          >
            Shuffle
          </button>
        </div>

        <div class="px-4 pb-1 pt-5 text-[11px] uppercase tracking-wider text-faint">
          Whom to follow
        </div>
        <div class="pb-4">
          <p :if={@suggestions == []} class="px-4 py-1 text-xs italic text-faint">
            Friend-of-friend suggestions will appear here.
          </p>
          <.link
            :for={s <- @suggestions}
            navigate={profile_href(s["id"])}
            title={CountWords.phrase(s["followers"], "follower")}
            class="flex items-center gap-2 px-4 py-1 text-xs text-muted hover:bg-raised hover:text-paper"
          >
            <Avatar.avatar
              id={s["id"]}
              size={16}
              image={image_of(s["id"], @profiles)}
              rev={@blob_rev}
            />
            <span class="min-w-0 truncate">{Ident.display_name(s["id"], @profiles)}</span>
            <Relationship.badge standing={Map.get(@relationships, s["id"])} class="ml-auto" />
          </.link>
          <button
            type="button"
            phx-click="refresh-suggestions"
            disabled={@suggestions_pending}
            title="Pick a new set of suggestions"
            aria-label="Pick a new set of suggestions"
            class={[
              "w-full px-4 py-1 text-left text-[11px] text-faint transition",
              unless(@suggestions_pending, do: "hover:bg-raised hover:text-paper")
            ]}
          >
            {if @suggestions_pending, do: "Finding…", else: "Shuffle"}
          </button>
        </div>

        <%!-- The marks beside names, spelled out in one place. Collapsed
        by default: the rail is for people, and a reader who already
        knows a mark can hover it instead of opening this. --%>
        <Relationship.legend />
      </:rail>

      <div class="flex min-w-0 flex-1 flex-col">
        <header class="flex h-11 shrink-0 items-center gap-2 border-b border-edge bg-panel px-4">
          <nav class="flex shrink-0 items-center gap-1" aria-label="Feeds">
            <%!-- A global search spans every tab, so no tab looks selected
            while one is active. Clicking one leaves search and selects it. --%>
            <.feed_tab
              :for={{v, label} <- @left_views}
              v={v}
              label={label}
              current={if @q == "", do: @view, else: nil}
            />
          </nav>
          <%!-- The search takes whatever width the row can spare and
          caps at 18rem, so narrow windows shrink the box instead of
          clipping the Mentions tab. The index light rides beside the
          box it qualifies. --%>
          <div class="flex min-w-0 max-w-72 flex-1 items-center gap-2">
            <form
              id="feed-search"
              phx-change="search"
              phx-submit="search"
              class="min-w-0 flex-1"
              role="search"
            >
              <input
                id="feed-search-input"
                type="search"
                name="q"
                value={@q}
                phx-debounce="600"
                phx-hook="FeedSearch"
                placeholder="Search"
                aria-label="Search posts"
                class="h-9 w-full rounded-full border border-edge bg-input px-3 text-sm text-paper transition placeholder:text-dim focus:border-focus focus:outline-none focus:ring-2 focus:ring-focus"
              />
            </form>
            <%!-- The syntax is here before a search comes up empty: a
            reader who does not know the fields cannot guess them. --%>
            <details id="search-filters" class="relative shrink-0">
              <summary
                aria-label="Search filters"
                title="Search filters"
                class="flex h-9 w-9 cursor-pointer list-none items-center justify-center rounded-full border border-edge bg-input text-sm text-dim transition hover:bg-raised hover:text-paper focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus"
              >
                ?
              </summary>
              <div class="absolute right-0 top-full z-20 mt-1 w-64 rounded border border-edge bg-panel p-3 text-xs text-dim shadow-lg">
                <p class="font-medium text-paper">Narrow a search</p>
                <ul class="mt-2 space-y-1">
                  <li>
                    <code class="font-mono text-dim">author:~name</code>
                    or <code class="font-mono text-dim">from:name</code> — one person's posts
                  </li>
                  <li>
                    <code class="font-mono text-dim">channel:#tag</code> — one channel
                  </li>
                  <li><code class="font-mono text-dim">/</code> focuses the box</li>
                </ul>
              </div>
            </details>
            <span
              id="search-index-status"
              data-status={index_status_key(@index_status)}
              title={index_status_title(@index_status)}
              role="status"
              aria-label={index_status_title(@index_status)}
              class={["flex shrink-0 items-center", index_status_tone(@index_status)]}
            >
              <span class={[
                "h-2 w-2 rounded-full bg-current transition-shadow",
                index_status_glow(@index_status)
              ]}></span>
            </span>
          </div>
          <nav class="flex shrink-0 items-center gap-1" aria-label="Mentions">
            <.feed_tab
              :for={{v, label} <- @right_views}
              v={v}
              label={label}
              current={if @q == "", do: @view, else: nil}
            />
          </nav>
        </header>

        <div id="feed-scroller" phx-hook="FeedScroll" class="flex-1 overflow-y-auto">
          <%!-- A reading column, not a full-bleed sheet: past about
          eighty characters a line the eye loses the start of the
          next one, and this feed was running to 160. --%>
          <div id="feed-column" phx-hook="ClampRows" class="mx-auto w-full max-w-2xl">
            <div
              :if={@engine_stalled}
              id="engine-stalled"
              role="status"
              class="flex flex-wrap items-center gap-x-3 gap-y-2 border-b border-edge bg-raised px-4 py-3 text-sm text-sub"
            >
              <p class="min-w-0 flex-1">
                The engine is not answering. HighWire keeps trying to start it.
              </p>
              <button
                type="button"
                phx-click="restart-engine"
                disabled={@engine_restarting}
                class="rounded border border-edge px-2 py-1 text-xs text-paper transition hover:bg-panel disabled:opacity-50"
              >
                {if @engine_restarting, do: "Restarting…", else: "Restart engine"}
              </button>
              <.link navigate="/diagnostics" class="text-xs text-accent hover:underline">
                Diagnostics
              </.link>
              <p :if={@engine_note} class="w-full text-xs text-dim">{@engine_note}</p>
            </div>
            <form
              :if={@view in [:public, :private] and @q == ""}
              id="compose"
              phx-hook="Attach"
              data-attach-zone
              phx-submit="publish"
              phx-change="compose-draft"
              aria-busy={@compose_pending}
              class="border-b border-edge px-4 py-3"
            >
              <div class="flex gap-3">
                <Avatar.face
                  :if={@self_id}
                  id={@self_id}
                  profiles={@profiles}
                  size={40}
                  rev={@blob_rev}
                  class="mt-0.5 shrink-0"
                />
                <div class="min-w-0 flex-1">
                  <div class="relative">
                    <textarea
                      id="compose-body"
                      name="body"
                      phx-hook="Mentions"
                      phx-debounce="300"
                      readonly={@compose_pending}
                      placeholder="Write a post…"
                      rows="3"
                      class="w-full resize-none rounded border border-edge bg-input px-3 py-2 text-sm text-paper placeholder:text-dim focus:border-focus focus:outline-none"
                    >{@compose}</textarea>
                    <div
                      :if={@mention_suggestions != []}
                      id="mention-list"
                      class="absolute left-0 right-0 top-full z-10 mt-1 max-h-64 overflow-y-auto rounded border border-edge bg-panel shadow-lg"
                    >
                      <button
                        :for={{id, name} <- @mention_suggestions}
                        type="button"
                        data-mention-option
                        data-id={id}
                        data-name={name}
                        class="flex w-full items-center gap-2 px-3 py-1.5 text-left text-sm hover:bg-raised"
                      >
                        <Avatar.avatar
                          id={id}
                          size={16}
                          image={image_of(id, @profiles)}
                          rev={@blob_rev}
                          class="shrink-0"
                        />
                        <span class="min-w-0 truncate text-paper">{name}</span>
                        <Relationship.badge standing={Map.get(@relationships, id)} />
                        <span class="ml-auto shrink-0 font-mono text-[10px] text-faint">
                          {Ident.short_id(id)}
                        </span>
                      </button>
                    </div>
                  </div>
                  <div :if={@view == :private} class="mt-2 rounded border border-edge bg-input p-2">
                    <p class="mb-1 text-xs text-faint">
                      Private thread. Choose who can read it.
                    </p>
                    <div
                      :if={@all_contacts == []}
                      class="text-xs italic text-dim"
                    >
                      Follow someone first. There is no one to send to yet.
                    </div>
                    <div class="flex max-h-40 flex-wrap gap-2 overflow-y-auto">
                      <label
                        :for={id <- @all_contacts}
                        class="flex cursor-pointer items-center gap-1.5 rounded border border-edge px-2 py-1 text-xs hover:bg-raised"
                      >
                        <input
                          type="checkbox"
                          name="recipients[]"
                          value={id}
                          checked={id in @private_recipients}
                        />
                        <Avatar.avatar
                          id={id}
                          size={16}
                          image={image_of(id, @profiles)}
                          rev={@blob_rev}
                        />
                        <span class="min-w-0 truncate text-paper">
                          {Ident.display_name(id, @profiles)}
                        </span>
                        <Relationship.badge standing={Map.get(@relationships, id)} />
                      </label>
                    </div>
                  </div>
                  <p :if={@compose_error} role="alert" class="mt-1 text-xs text-bad">
                    {@compose_error}
                  </p>
                  <%!-- A publish can take a while, and a still button alone
                  reads as a stall. This says the words are kept while the
                  answer is out, so the wait is never mistaken for a loss. --%>
                  <p
                    :if={@compose_pending}
                    id="compose-status"
                    role="status"
                    class="mt-1 flex items-center gap-1.5 text-xs text-info"
                  >
                    <span class="h-1.5 w-1.5 shrink-0 animate-pulse rounded-full bg-current"></span>
                    Publishing to the network. Your post stays in the box until it goes through.
                  </p>
                  <p
                    id="compose-attach-status"
                    phx-update="ignore"
                    data-attach-status
                    role="status"
                    class="mt-1 text-xs text-faint"
                  >
                  </p>
                  <div class="mt-2 flex items-center justify-end gap-3">
                    <span :if={@self_id} class="mr-auto min-w-0 truncate text-xs text-faint">
                      Posting as {Ident.display_name(@self_id, @profiles)}
                    </span>
                    <label
                      class="btn cursor-pointer"
                      title="Attach an image, or paste or drop one here"
                    >
                      Attach <input type="file" accept="image/*" data-attach-input class="hidden" />
                    </label>
                    <button
                      type="submit"
                      class="btn btn-primary"
                      phx-disable-with="Publishing…"
                      disabled={@compose_pending}
                    >
                      {if @compose_pending, do: "Publishing…", else: "Publish"}
                    </button>
                  </div>
                </div>
              </div>
            </form>

            <p :if={@status == :connecting} class="px-4 py-3 text-sm text-info">
              Loading full feed…
            </p>
            <p :if={@status == :loading} class="px-4 py-3 text-sm text-info">
              Loading feeds…
            </p>
            <p :if={@status == :disabled} class="px-4 py-3 text-sm text-dim">
              Publishing is turned off in this configuration.
            </p>
            <p
              :if={@status == :ok and @q != "" and @search_state == :pending}
              role="status"
              class="px-4 py-3 text-sm text-info"
            >
              Searching…
            </p>
            <p
              :if={@status == :ok and @q != "" and @search_state == :stalled}
              role="status"
              class="px-4 py-3 text-sm text-warn"
            >
              Some results may be missing.
            </p>
            <%!-- An empty result is where a query that needs narrowing is
            most likely to be, so the syntax is said here rather than
            left to be guessed. An index that cannot answer has nothing
            to teach, and this is one status region so a screen reader
            hears the syntax arrive with the message. --%>
            <div :if={@empty_search?} role="status" class="px-4 pb-3 pt-3">
              <p class="text-sm text-dim">{search_empty_message(@index_status, @q)}</p>
              <p
                :if={@index_status != :unavailable}
                id="search-syntax-hint"
                class="pt-1 text-xs text-faint"
              >
                Add <code class="font-mono text-dim">author:~name</code>
                to search one person's posts, or <code class="font-mono text-dim">channel:#tag</code>
                to search one channel.
              </p>
            </div>
            <p
              :if={@status == :ok and @rows == [] and @view == :private and @q == ""}
              class="px-4 py-3 text-sm text-dim"
            >
              No private messages yet.
            </p>
            <p
              :if={@status == :ok and @rows == [] and @view != :private and @q == ""}
              class="px-4 pt-3 text-sm text-dim"
            >
              No messages yet.
            </p>
            <p
              :if={@status == :ok and @rows == [] and @view != :private and @q == ""}
              class="px-4 pb-3 text-sm text-dim"
            >
              A pub is how a new identity meets the network. <.link
                navigate="/network"
                class="text-accent underline-offset-2 hover:underline"
              >
                Join one on the Network page
              </.link>.
            </p>

            <%= if @q != "" and @search_hits != [] do %>
              <section id="search-results" class="border-b border-edge">
                <p
                  role="status"
                  class="px-4 pb-1 pt-3 text-[11px] uppercase tracking-wider text-faint"
                >
                  {search_count(@search_hits)}
                </p>
                <article
                  :for={h <- @search_hits}
                  id={hit_dom_id(h.key)}
                  phx-hook={hit_hook(h.key)}
                  data-key={h.key}
                  role="link"
                  tabindex="0"
                  aria-label={open_post_label(Ident.display_name(h.author, @profiles))}
                  class="flex cursor-pointer gap-3 border-b border-edge-soft px-4 py-3 transition last:border-b-0 hover:bg-raised focus-visible:bg-raised focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-inset"
                >
                  <div :if={is_binary(h.author)} class="shrink-0">
                    <Avatar.face
                      id={h.author}
                      profiles={@profiles}
                      rev={@blob_rev}
                      size={30}
                      class="mt-0.5"
                    />
                  </div>
                  <div class="min-w-0 flex-1">
                    <div class="flex items-baseline gap-2 text-xs">
                      <.link
                        :if={href = profile_href(h.author)}
                        navigate={href}
                        class="truncate font-medium text-paper hover:underline"
                      >
                        {Ident.display_name(h.author, @profiles)}
                      </.link>
                      <span
                        :if={profile_href(h.author) == nil}
                        class="truncate font-medium text-paper"
                      >
                        {Ident.display_name(h.author, @profiles)}
                      </span>
                      <Relationship.badge standing={Map.get(@relationships, h.author)} />
                      <span class="shrink-0 text-faint">{format_ts(h.ts)}</span>
                    </div>
                    <p class="mt-0.5 whitespace-pre-wrap break-words text-sm text-ink">
                      {snippet_hit(h.text, @q)}
                    </p>
                  </div>
                </article>
              </section>
            <% end %>

            <%!-- The one action here that can undo itself also says so:
            the heart fills on the press, and a refusal empties it with
            this line under it. --%>
            <p :if={@like_error} role="alert" class="px-4 py-3 text-xs text-bad">
              {@like_error}
            </p>

            <div
              :for={row <- @rows}
              :if={@local_rows?}
              id={dom_id("row-", row)}
              class="border-b border-edge-soft"
            >
              <.post_row
                :if={row.kind in [:thread, :post]}
                row={row}
                ctx={@as}
                arrived={@arrived}
              />
              <.vote_row :if={row.kind == :vote} row={row} ctx={@as} />
              <.contact_row :if={row.kind == :contact} row={row} ctx={@as} />
              <.other_row :if={row.kind == :other} row={row} ctx={@as} />
            </div>

            <p
              :if={@loading?}
              id="feed-loading"
              role="status"
              class="px-4 py-3 text-sm text-info"
            >
              Loading more…
            </p>

            <p
              :if={@load_failed?}
              id="feed-page-error"
              role="status"
              class="px-4 py-3 text-sm text-bad"
            >
              Older posts did not load.
            </p>

            <div :if={@more and @q == ""} id="feed-sentinel" phx-hook="InfiniteScroll" class="h-px">
            </div>

            <button
              :if={@load_more?}
              id="feed-load-more"
              type="button"
              phx-click="load-more"
              disabled={@load_more_pending?}
              class={[
                "px-4 py-3 text-left text-sm text-info transition",
                unless(@load_more_pending?, do: "hover:text-paper")
              ]}
            >
              {@load_more_label}
            </button>

            <p :if={@finished?} id="feed-end" class="px-4 py-3 text-sm text-dim">
              End of feed.
            </p>
          </div>
        </div>
      </div>
    </Shell.app>
    """
  end

  attr :v, :atom, required: true
  attr :label, :string, required: true
  attr :current, :atom, required: true

  defp feed_tab(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="view"
      phx-value-v={@v}
      data-pref-tab={if(@v == :participating, do: "participating")}
      aria-current={if @current == @v, do: "true"}
      class={[
        "rounded px-2 py-1 text-xs transition",
        @current == @v and "bg-active font-medium text-paper",
        @current != @v and "text-dim hover:bg-raised hover:text-paper"
      ]}
    >
      {@label}
    </button>
    """
  end

  attr :row, :map, required: true
  attr :ctx, :map, required: true

  # The replies under a row, newest last so the thread reads downward. A
  # preview is a reply in its own right, so it opens that reply and not the
  # row it previews: the post view lands on the message it was opened with.
  defp reply_previews(assigns) do
    assigns = assign(assigns, :recent, Map.get(assigns.row, :recent, []))

    ~H"""
    <div :if={@recent != []} class="mt-2 space-y-1.5 border-l border-edge pl-3">
      <.link
        :for={reply <- Enum.reverse(@recent)}
        navigate={post_href(reply["key"])}
        class="flex items-baseline gap-2"
      >
        <Avatar.avatar
          id={author_of(reply)}
          size={16}
          image={image_of(author_of(reply), @ctx.profiles)}
          rev={@ctx.rev}
          class="self-center"
        />
        <span class="shrink-0 text-xs font-medium text-muted">
          {Ident.display_name(author_of(reply), @ctx)}
        </span>
        <Relationship.badge standing={standing(@ctx, author_of(reply))} />
        <span class="min-w-0 truncate text-xs text-sub">
          <span :if={parent = reply_parent_name(reply, @ctx)} class="text-faint">
            ↳ {parent}:
          </span>
          {snippet(reply, @ctx)}
        </span>
        <span class="ml-auto shrink-0 text-[11px] text-faint">
          <.age ts={ts(reply)} />
        </span>
      </.link>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :ctx, :map, required: true
  attr :arrived, :map, default: MapSet.new(), doc: "row uids lighting up this wave"

  defp post_row(assigns) do
    raw_text = text(assigns.row.msg)

    likers = Map.get(assigns.ctx.likes_by || %{}, like_target(assigns.row), [])

    assigns =
      assigns
      |> assign(:author, author_of(assigns.row.msg))
      |> assign(:author_href, profile_href(author_of(assigns.row.msg)))
      |> assign(:text_body, raw_text)
      |> assign(:private?, Map.get(assigns.row, :private?, false))
      |> assign(:like_target, like_target(assigns.row))
      |> assign(:liked, like_target(assigns.row) in assigns.ctx.my_likes)
      |> assign(
        :like_pending,
        MapSet.member?(assigns.ctx.like_pending, like_target(assigns.row))
      )
      |> assign(:likers, likers)
      |> assign(
        :body_html,
        if(raw_text != "",
          do: Markdown.to_html(raw_text, blob_rev: assigns.ctx.rev),
          else: ""
        )
      )
      |> assign(:edit_note, edit_note(assigns.row, assigns.ctx))
      |> assign(:body_line, body_line(assigns.row.msg, assigns.ctx))
      |> assign(:expanded?, MapSet.member?(assigns.ctx.expanded, assigns.row.msg["key"]))
      |> assign(:meta, meta_line(assigns.row, assigns.ctx))

    ~H"""
    <article
      id={dom_id("post-", @row)}
      class={[
        "flex cursor-pointer gap-3 px-4 py-3 hover:bg-panel focus-visible:bg-panel focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus focus-visible:ring-inset",
        MapSet.member?(@arrived, row_uid(@row)) && "gossip-arrived"
      ]}
      phx-hook="OpenPost"
      data-key={open_key(@row)}
      role="link"
      tabindex="0"
      aria-label={open_post_label(Ident.display_name(@author, @ctx))}
    >
      <div class="w-10 shrink-0">
        <Avatar.face
          id={@author}
          profiles={@ctx}
          rev={@ctx.rev}
          size={40}
          class="mt-0.5"
        />
      </div>
      <div class="min-w-0 flex-1">
        <div class="flex flex-wrap items-baseline gap-x-2">
          <span class="text-sm font-semibold text-paper">
            <.link :if={@author_href} navigate={@author_href} class="hover:underline">
              {Ident.display_name(@author, @ctx)}
            </.link>
            <span :if={@author_href == nil}>{Ident.display_name(@author, @ctx)}</span>
          </span>
          <Relationship.badge standing={standing(@ctx, @author)} />
          <span class="text-xs text-faint"><.age ts={ts(@row.msg)} /></span>
          <%!-- One line: the row's own age, then the newest reply at its
          time, and activity only when it is newer than both. --%>
          <span :if={@meta} class="text-xs text-dim">
            {@meta.prefix}<.age ts={@meta.ts} />
          </span>
          <span
            :if={@row.activity > ts(@row.msg) and (@meta == nil or @row.activity > @meta.ts)}
            class="text-xs text-faint"
          >
            · active <.age ts={@row.activity} />
          </span>
          <span :if={@edit_note} class="text-xs text-faint" title={@edit_note}>
            · {@edit_note}
          </span>
          <span
            :if={@private?}
            class="rounded border border-edge px-1 text-[10px] uppercase text-faint"
          >
            private
          </span>
        </div>

        <div
          :if={@body_html != ""}
          class={["md-body mt-1 text-sm leading-5 text-ink", not @expanded? and "line-clamp-4"]}
          data-clamp-body
        >
          {raw(@body_html)}
        </div>

        <%!-- A message with no body still said something: a thread whose
        head is a follow or a block (someone answered it) would otherwise
        open on a blank line. The post page's message_line says the same
        sentence. --%>
        <p :if={@body_line} class="mt-1 text-sm italic text-sub">{@body_line}</p>

        <%!-- Rendered hidden: whether a body actually overflows four lines
        depends on width and markdown, which the server cannot know. The
        ClampRows hook measures and reveals this only where it does
        something. --%>
        <button
          :if={@body_html != ""}
          type="button"
          phx-click="expand"
          phx-value-key={@row.msg["key"]}
          data-clamp-toggle
          data-expanded={to_string(@expanded?)}
          hidden
          class="mt-1 text-xs text-accent hover:underline"
        >
          {if @expanded?, do: "Show fewer", else: "Show more"}
        </button>

        <div class="mt-1.5 flex items-center gap-4 text-xs text-dim">
          <span :if={@row.replies > 0}>{Timeline.reply_summary(@row.replies)}</span>
          <%!-- A wrap, so a post the whole crowd liked adds lines under
          it rather than pushing the row — and the column it sits in —
          sideways off the screen. --%>
          <div :if={@like_target} class="flex flex-wrap items-center gap-1.5">
            <Heart.pill key={@like_target} liked={@liked} pending={@like_pending} />
            <%!-- Every voter, each on their way to their profile: the
            faces are the count, so nothing is folded into a "+N". --%>
            <Likers.chips ids={@likers} profiles={@ctx.profiles} rev={@ctx.rev} />
          </div>
        </div>

        <.reply_previews row={@row} ctx={@ctx} />

        <p
          :if={@row.kind == :thread and not @row.rooted?}
          class="mt-1.5 text-xs italic text-faint"
        >
          The post this replies to isn't shown here.
        </p>
      </div>
    </article>
    """
  end

  attr :row, :map, required: true
  attr :ctx, :map, required: true

  defp vote_row(assigns) do
    author = author_of(assigns.row.msg)

    assigns =
      assigns
      |> assign(:author, author)
      |> assign(:author_name, Ident.display_name(author, assigns.ctx))
      |> assign(:author_href, profile_href(author))

    ~H"""
    <div class="flex items-center gap-3 px-4 py-2.5 text-sm text-sub hover:bg-panel">
      <%!-- The voter, not just the vote: their tile and their name both
      open their profile, so a face in the feed leads where every other
      face leads. --%>
      <.link
        :if={@author_href}
        navigate={@author_href}
        title={@author_name}
        aria-label={@author_name}
        class="block w-10 shrink-0"
      >
        <Avatar.avatar
          id={@author}
          size={24}
          image={image_of(@author, @ctx.profiles)}
          rev={@ctx.rev}
        />
      </.link>
      <div :if={@author_href == nil} class="w-10 shrink-0">
        <Avatar.avatar
          id={@author}
          size={24}
          image={image_of(@author, @ctx.profiles)}
          rev={@ctx.rev}
        />
      </div>
      <p class="min-w-0 flex-1">
        <.link :if={@author_href} navigate={@author_href} class="text-ink hover:underline">
          {@author_name}
        </.link>
        <span :if={@author_href == nil} class="text-ink">{@author_name}</span>
        <Relationship.badge standing={standing(@ctx, @author)} /> liked
        <span class="text-ink">{vote_target_label(@row.msg, @ctx)}</span>
      </p>
      <span class="ml-auto text-xs text-faint"><.age ts={ts(@row.msg)} /></span>
    </div>
    """
  end

  # The direction word between the author and the chips.
  defp contact_verb(:blocked), do: "blocked"
  defp contact_verb(:unfollowed), do: "unfollowed"
  defp contact_verb(:unblocked), do: "unblocked"
  defp contact_verb(_), do: "followed"

  attr :row, :map, required: true
  attr :ctx, :map, required: true

  # Feed rows carry the collapsed list for their relationship —
  # :followed, :blocked or :unfollowed, keyed by the row's :contact_action
  # (the Timeline groups contact edits by direction so a block never
  # masquerades as a follow). The flat window's individual contact
  # messages fall back to their single contact and its verb. The rest of the
  # list hides behind "and several more", in words, and that button toggles
  # it (same expand event as post bodies); each chip links to that feed's
  # profile.
  defp contact_row(assigns) do
    action = Map.get(assigns.row, :contact_action, :followed)
    people = Map.get(assigns.row, action) || [content(assigns.row.msg)["contact"]]

    people = Enum.filter(people, &is_binary/1)
    expanded? = MapSet.member?(assigns.ctx.expanded, assigns.row.msg["key"])

    assigns =
      assigns
      |> assign(:author, author_of(assigns.row.msg))
      |> assign(:verb, contact_verb(action))
      |> assign(:people, people)
      |> assign(:shown, if(expanded?, do: people, else: Enum.take(people, 3)))
      |> assign(:expanded?, expanded?)

    ~H"""
    <div class="px-4 py-2.5 text-sm text-sub hover:bg-panel">
      <div class="flex items-center gap-3">
        <div class="w-10 shrink-0">
          <Avatar.face id={@author} profiles={@ctx} rev={@ctx.rev} size={24} />
        </div>
        <%!-- A div, not a p: each chip carries the avatar component's
      own div, and a div inside a p makes the HTML parser close the p —
      which flattened the chips into siblings of this row and pushed
      the timestamp off the page. --%>
        <div class="min-w-0 flex-1">
          <.link
            :if={href = profile_href(@author)}
            navigate={href}
            class="text-ink hover:underline"
          >
            {Ident.display_name(@author, @ctx)}
          </.link>
          <span :if={profile_href(@author) == nil} class="text-ink">
            {Ident.display_name(@author, @ctx)}
          </span>
          <Relationship.badge standing={standing(@ctx, @author)} class="ml-1 align-middle" />
          {@verb}
          <span class="ml-1 inline-flex flex-wrap items-center gap-x-3 gap-y-1 align-middle">
            <span :for={fid <- @shown} class="inline-flex items-center gap-1.5">
              <.link
                navigate={profile_href(fid)}
                class="inline-flex items-center gap-1.5 hover:opacity-80"
              >
                <Avatar.avatar
                  id={fid}
                  size={16}
                  image={image_of(fid, @ctx.profiles)}
                  rev={@ctx.rev}
                />
                <span class="text-ink hover:underline">{Ident.display_name(fid, @ctx)}</span>
              </.link>
              <Relationship.badge standing={standing(@ctx, fid)} />
            </span>
            <button
              :if={length(@people) > length(@shown)}
              type="button"
              phx-click="expand"
              phx-value-key={@row.msg["key"]}
              class="text-accent hover:underline"
            >
              and {CountWords.more(length(@people) - length(@shown))}
            </button>
            <button
              :if={@expanded? and length(@people) > 3}
              type="button"
              phx-click="expand"
              phx-value-key={@row.msg["key"]}
              class="text-accent hover:underline"
            >
              Show fewer
            </button>
          </span>
          <span :if={Map.get(@row, :replies, 0) > 0} class="ml-1 text-xs text-dim">
            {Timeline.reply_summary(Map.get(@row, :replies, 0))}
          </span>
        </div>
        <span class="ml-auto shrink-0 text-xs text-faint"><.age ts={ts(@row.msg)} /></span>
      </div>
      <.reply_previews row={@row} ctx={@ctx} />
    </div>
    """
  end

  attr :row, :map, required: true
  attr :ctx, :map, required: true

  defp other_row(assigns) do
    # A run of the same unknown type is one fact, not several: the row
    # names the type once and says there were some of them. The newest
    # message anchors it.
    #
    # A run of channel toggles is one row too, so it lists the channels
    # it touched — three at a time, with the rest behind a "+N more" count,
    # a figure because the channels themselves are named beside it.
    channels = Map.get(assigns.row, :channels)
    expanded? = MapSet.member?(assigns.ctx.expanded, assigns.row.msg["key"])
    shown = if expanded?, do: channels || [], else: Enum.take(channels || [], 3)

    description =
      cond do
        channels != nil ->
          MessageText.describe_channels(assigns.row.channel_action, shown)

        Map.get(assigns.row, :other_count, 1) > 1 ->
          MessageText.describe_spate(assigns.row.msg)

        true ->
          MessageText.describe(assigns.row.msg, assigns.ctx)
      end

    assigns =
      assigns
      |> assign(:href, profile_href(author_of(assigns.row.msg)))
      |> assign(:description, description)
      |> assign(:channels, channels)
      |> assign(:shown, shown)
      |> assign(:expanded?, expanded?)

    ~H"""
    <div class="flex items-center gap-3 px-4 py-2.5 text-sm italic text-faint hover:bg-panel">
      <div class="w-10 shrink-0">
        <Avatar.face
          id={author_of(@row.msg)}
          profiles={@ctx}
          rev={@ctx.rev}
          size={24}
        />
      </div>
      <p class="min-w-0 flex-1">
        <span class="not-italic text-ink">
          <.link :if={@href} navigate={@href} class="hover:underline">
            {Ident.display_name(author_of(@row.msg), @ctx)}
          </.link>
          <span :if={@href == nil}>{Ident.display_name(author_of(@row.msg), @ctx)}</span>
        </span>
        <Relationship.badge standing={standing(@ctx, author_of(@row.msg))} class="ml-1 align-middle" />
        {@description}
        <button
          :if={@channels != nil and length(@channels) > length(@shown)}
          type="button"
          phx-click="expand"
          phx-value-key={@row.msg["key"]}
          class="not-italic text-accent hover:underline"
        >
          +{length(@channels) - length(@shown)} more
        </button>
        <button
          :if={@expanded? and @channels != nil and length(@channels) > 3}
          type="button"
          phx-click="expand"
          phx-value-key={@row.msg["key"]}
          class="not-italic text-accent hover:underline"
        >
          Show fewer
        </button>
      </p>
      <span class="ml-auto not-italic text-xs text-faint"><.age ts={ts(@row.msg)} /></span>
    </div>
    """
  end

  # -- payload / assigns -------------------------------------------------

  defp assign_payload(socket, %{feed: feed} = payload) do
    # Accumulate: a cursor page may have asked Timeline for profiles
    # this payload never carried, and the next payload (status-only
    # broadcasts carry no profiles) must not evict them.
    profiles =
      Map.merge(Map.get(socket.assigns, :profiles, %{}), Map.get(payload, :profiles, %{}))

    # Alphabetical by displayed name — the sidebar used to show raw
    # follow-graph order, which reads as random.
    contacts =
      payload.follows
      |> Enum.reject(&(&1 == payload.self_id))
      |> Enum.sort_by(&String.downcase(Ident.display_name(&1, profiles)))

    # The collapsed rail is a draw HighWire.Contacts holds until the
    # follow list changes, so it never churns under a payload broadcast.
    # The expanded list stays the full alphabetical roll.
    sidebar_contacts = Map.get(payload, :contacts, [])

    socket
    |> assign(:feed, feed)
    |> assign(:messages, Map.get(payload, :messages, []))
    |> assign(:like_counts, payload.like_counts)
    |> assign(:likes_by, Map.get(payload, :likes_by, %{}))
    |> assign(:my_likes, Map.get(payload, :my_likes, []))
    |> assign(:index, payload.index)
    |> assign(:self_id, payload.self_id)
    |> assign(:blocked, Map.get(payload, :blocked, []))
    |> assign(:profiles, profiles)
    |> assign(:blob_rev, Map.get(payload, :blob_rev, 0))
    |> assign(:sidebar_contacts, sidebar_contacts)
    |> assign(:all_contacts, contacts)
    |> assign(:suggestions, Map.get(payload, :suggestions, []))
    # An answer ends the "Finding…" hold: a fresh set replaces the
    # rows, and one that came back the same says there was nothing new.
    |> assign(:suggestions_pending, false)
  end

  defp assign_payload(socket, _payload) do
    socket
    |> assign(:feed, @empty_payload.feed)
    |> assign(:messages, @empty_payload.messages)
    |> assign(:like_counts, @empty_payload.like_counts)
    |> assign(:likes_by, @empty_payload.likes_by)
    |> assign(:my_likes, @empty_payload.my_likes)
    |> assign(:index, @empty_payload.index)
    |> assign(:self_id, nil)
    |> assign(:blocked, [])
    |> assign(:profiles, Map.get(socket.assigns, :profiles, %{}))
    |> assign(:blob_rev, 0)
    |> assign(:sidebar_contacts, Map.get(socket.assigns, :sidebar_contacts, []))
    |> assign(:all_contacts, Map.get(socket.assigns, :all_contacts, []))
    |> assign(:suggestions, @empty_payload.suggestions)
    |> assign(:suggestions_pending, false)
  end

  # -- row selection ------------------------------------------------------
  # Search runs over everything the client holds, not just the rows the
  # viewport happened to load: the direct row filter (root author/text,
  # followed ids) plus every window message — replies included, which the
  # row filter alone never sees — mapped back to its thread row.
  defp search_rows(assigns, page_rows) do
    case assigns.q do
      "" ->
        page_rows

      q ->
        query = q |> SearchQuery.parse() |> named_authors(assigns.profiles)
        direct = Enum.filter(page_rows, &matches_query?(&1, query))
        known = MapSet.new(direct, &row_uid/1)

        window_rows = matched_threads(assigns.messages, query)

        window =
          assigns.feed
          |> Enum.filter(fn row ->
            in_scope?(assigns.view, row, assigns.self_id) and
              row_uid(row) in window_rows and
              not MapSet.member?(known, row_uid(row))
          end)

        Enum.sort_by(direct ++ window, & &1.activity, :desc)
    end
  end

  # A feed id says nothing to a reader who knows the person by name, so
  # a name in the author field answers the ids it belongs to as well.
  # Only the loaded profiles can say which those are.
  defp named_authors(query, profiles) when is_map(profiles) do
    case query.author do
      [name] ->
        ids =
          for {id, _profile} <- profiles,
              String.contains?(String.downcase(Ident.display_name(id, profiles)), name),
              do: id

        SearchQuery.with_author_ids(query, ids)

      _ ->
        query
    end
  end

  defp named_authors(query, _profiles), do: query

  defp visible_hits(assigns, rows) do
    blocked = MapSet.new(Map.get(assigns, :blocked, []))
    on_screen = MapSet.new(rows, &row_uid/1)

    Enum.reject(assigns.search_hits, fn hit ->
      MapSet.member?(blocked, hit.author) or MapSet.member?(on_screen, hit.key)
    end)
  end

  defp matched_threads(messages, query) do
    messages
    |> Enum.filter(fn msg ->
      SearchQuery.match?(query, author_of(msg), text(msg), content(msg)["channel"])
    end)
    |> Enum.map(&thread_id/1)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  # The row a message belongs to, as the payload already resolved it: each
  # post the fold filed carries the head it was grouped under, and walking
  # the window here cannot reproduce that answer — the projection drops
  # `branch`, and a parent that has aged out cannot be followed — so it
  # would name an intermediate parent, or nothing. Non-posts (votes,
  # abouts) key no row, so they contribute nothing; a message that is its
  # own row the row filter has already found.
  defp thread_id(msg) do
    case Map.get(msg, "root_key") do
      root when is_binary(root) -> root
      _ -> nil
    end
  end

  defp matches_query?(row, query) do
    SearchQuery.match?(
      query,
      author_of(row.msg),
      text(row.msg),
      content(row.msg)["channel"]
    ) or SearchQuery.match_names?(query, contact_people(row))
  end

  # -- view filters ------------------------------------------------------

  # Participating (Patchwork's tab): threads we have posted into — our
  # root or our reply. The Timeline already marks that as row.self?;
  # other activity rows are not threads, so they stay out. A contact row is
  # the one the collapse creates: our reply to a follow change is drawn on
  # it, so it carries our part and has to stay.
  defp participating?(%{kind: kind} = row) when kind in [:thread, :post], do: row.self?
  defp participating?(%{kind: :contact} = row), do: Map.get(row, :self?, false)
  defp participating?(_row), do: false

  # Mentions: the Timeline marks each row when any message in the thread
  # (root included) carries our id in its text — matching at row level
  # keeps threads whose root never reached the window.
  defp mention_match?(%{kind: kind} = row) when kind in [:thread, :post] do
    Map.get(row, :mentioned?, false)
  end

  # A contact row a mentioning reply folded onto carries that reply, and
  # the mention with it.
  defp mention_match?(%{kind: :contact} = row), do: Map.get(row, :mentioned?, false)

  defp mention_match?(_row), do: false

  # -- search index status light -----------------------------------------
  # SearchIndex.status/0 (an ETS read) as a one-dot answer to "can I
  # trust the search box right now?" — it sits beside the box itself.
  # The light carries the state; the tooltip carries the detail:
  # filled and steady once caught up, pulsing while work is in flight,
  # dark where there is no index to trust.

  defp index_status_key(:live), do: "live"
  defp index_status_key(:reconnecting), do: "reconnecting"
  defp index_status_key(:unavailable), do: "unavailable"
  defp index_status_key(:disabled), do: "disabled"
  defp index_status_key(:connecting), do: "connecting"
  defp index_status_key({:crawling, _}), do: "crawling"

  # The dot fills from the tone's colour and haloes itself with
  # currentColor, so one class list drives both fill and glow.
  defp index_status_glow(:live), do: "shadow-[0_0_6px_currentColor]"
  defp index_status_glow(:unavailable), do: "shadow-[0_0_6px_currentColor]"
  defp index_status_glow(:disabled), do: ""
  defp index_status_glow(_working), do: "animate-pulse shadow-[0_0_6px_currentColor]"

  defp index_status_tone(:live), do: "text-ok"
  defp index_status_tone(:reconnecting), do: "text-warn"
  defp index_status_tone(:unavailable), do: "text-bad"
  defp index_status_tone(:disabled), do: "text-dim"
  defp index_status_tone(_connecting_or_crawling), do: "text-info"

  defp index_status_title(:disabled),
    do: "Search is turned off in this configuration"

  defp index_status_title(:unavailable),
    do: "Search is unavailable right now"

  defp index_status_title(:connecting),
    do: "Connecting and getting search ready"

  defp index_status_title(:reconnecting),
    do: "Reconnecting and catching up"

  defp index_status_title(:live),
    do: "Search is up to date"

  defp index_status_title({:crawling, _}),
    do: "Search is still warming up, so results may be incomplete"

  defp search_empty_message(status, q) do
    "Nothing matches #{search_label(q)}#{search_status_note(status)}"
  end

  defp search_status_note({:crawling, _}), do: " yet. Search is still warming up."
  defp search_status_note(:connecting), do: " yet. Still connecting."
  defp search_status_note(:reconnecting), do: " yet. Search is catching up."
  defp search_status_note(_status), do: "."

  # What the query asked for in the reader's own terms: the quoted part
  # is the words, never the field syntax they typed at it.
  defp search_label(q) do
    query = SearchQuery.parse(q)
    words = Enum.join(query.words, " ")

    case {words, query.author, query.channel} do
      {"", nil, channel} when is_binary(channel) -> "any post in ##{channel}"
      {"", [author], _} -> "any post by @#{author}"
      {words, [author], _} -> "“#{words}” by @#{author}"
      {words, nil, channel} when is_binary(channel) -> "“#{words}” in ##{channel}"
      {words, nil, nil} -> "“#{words}”"
      _ -> "that search"
    end
  end

  # A full result list is the newest the index kept, not everything
  # there is, so it says so without a figure; a shorter list is counted
  # in words like every other quantity.
  defp search_count(hits) do
    count = length(hits)
    max = SearchIndex.max_hits()

    if count >= max do
      "The newest matches"
    else
      CountWords.phrase(count, "match", "matches")
    end
  end

  # -- message helpers ---------------------------------------------------

  defp content(msg) do
    case msg do
      %{"value" => %{"content" => c}} when is_map(c) -> c
      _ -> %{}
    end
  end

  # A blocked feed's activity is not the reader's to read: its rows leave
  # the tab the moment the block lands, and a page that still carries them
  # does not bring them back. Unblocking returns them with a fresh page.
  defp blocked_author?(row, blocked), do: MapSet.member?(blocked, author_of(row.msg))

  # A real message carries its author's feed id — a key — so it always has
  # a name. A row with no author on it names nobody rather than inventing
  # an unknown feed.
  defp author_of(msg), do: msg["value"]["author"] || ""
  defp text(msg), do: content(msg)["text"] || ""

  defp ts(msg) do
    case msg["value"]["timestamp"] do
      t when is_number(t) -> round(t)
      _ -> 0
    end
  end

  # One-line plain preview of a recent reply. The markdown renders
  # first — so **bold**, > quotes and [links](…) preview as their text
  # instead of their source — then tags drop out, entities decode, and
  # the line clamps. A message with no text at all describes itself in
  # a sentence instead (a block, a like, a channel toggle), so the
  # preview line never comes up blank. Public (with @doc false) for
  # direct tests.
  @doc false
  def snippet(msg, ctx \\ %{rev: nil}) do
    case text(msg) do
      "" -> MessageText.describe(msg, ctx)
      body -> snippet_of(body, Map.get(ctx, :rev))
    end
  end

  # The name a nested preview answers, when the payload's index knows the
  # parent's author. A reply to the thread's head has no marker, and an
  # unknown parent leaves the line as the reply's own words.
  defp reply_parent_name(reply, ctx) do
    with key when is_binary(key) <- Map.get(reply, :reply_to),
         id when is_binary(id) <- Map.get(ctx, :index, %{})[key] do
      Ident.display_name(id, ctx)
    end
  end

  # The rendered HTML is immediately stripped back to text, so the
  # preview depends only on the source — the blob revision only ever
  # changes a tag we drop. Memoize on the source alone: this ran once
  # per reply per timeline render and was, by the profiler, the single
  # hottest frame in the VM.
  defmemop snippet_of(source, rev), expires_in: @snippet_ttl_ms do
    source
    |> media_markers()
    |> Markdown.to_html(blob_rev: rev)
    |> String.replace(~r/<[^>]*>/, " ")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#x27;", "'")
    |> String.replace("&amp;", "&")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 120)
  end

  # A preview names the media a reply carries: what the bytes are, not
  # always a picture.
  defp media_markers(source) do
    Regex.replace(@image_re, source, fn _whole, _alt, target ->
      if String.starts_with?(target, "&"), do: Markdown.marker(target), else: "[image]"
    end)
  end

  # Author names open that feed's neutral identity view.
  # The path a message is read at: its key as url-safe base64, because
  # raw message ids contain "/" and cannot ride in a route as-is.
  defp post_href(key) when is_binary(key),
    do: "/post/" <> Base.url_encode64(key, padding: false)

  defp post_href(_key), do: nil

  defp profile_href("@" <> _ = id), do: "/profile?id=" <> URI.encode_www_form(id)
  defp profile_href(_id), do: nil

  defp image_of(id, _profiles) when not is_binary(id), do: nil
  defp image_of(id, %{profiles: profiles}), do: image_of(id, profiles)

  defp image_of(id, profiles) when is_map(profiles) do
    case profiles do
      %{^id => %{image: image}} -> image
      _ -> nil
    end
  end

  # The newest reply, named on the row's own line at the time that reply
  # carries. Two names beside one time would read as if both replied then.
  # The row's activity can be later — an edit of the root moves the row up
  # without anyone replying — so it stands on its own and shows only when
  # it is newer than this reply.
  defp meta_line(%{kind: :thread, replies: replies, recent: [reply | _]}, ctx)
       when replies > 0 do
    %{
      # A no-break space keeps the dot with the name when the line wraps.
      prefix: "·\u00A0#{Ident.display_name(author_of(reply), ctx)} replied ",
      ts: Timeline.bump_ts(reply)
    }
  end

  defp meta_line(_row, _ctx), do: nil

  # The row already carries the newest revision's text; `edited_by`
  # (the authors of the head's own revisions) is the only sign the
  # reader gets that what they see is a revision. A lone editor is the
  # author already on the row, so it reads as a plain "edited"; several
  # name everyone who touched it.
  defp edit_note(row, ctx) do
    case Enum.uniq(Map.get(row, :edited_by, [])) do
      [] -> nil
      [_single] -> "edited"
      editors -> "edited by " <> editors_label(editors, ctx)
    end
  end

  defp editors_label(editors, ctx) do
    shown = editors |> Enum.take(2) |> Enum.map_join(", ", &Ident.display_name(&1, ctx))
    if length(editors) > 2, do: "#{shown} +#{length(editors) - 2}", else: shown
  end

  # The message a row's title click opens: the one the row shows. A
  # thread row whose head is a revision opens the post it revised
  # instead — a revision has no thread of its own, and the post is the
  # message its replies and likes hang from.
  defp open_key(%{kind: :thread, root_key: key, msg: msg}) when is_binary(key) do
    if content(msg)["type"] == "post-edit", do: key, else: msg["key"]
  end

  defp open_key(%{msg: msg}), do: msg["key"]
  defp open_key(_row), do: nil

  # The sentence a message with no text of its own writes in the row's
  # body — nil when it has text and the markdown says it instead.
  defp body_line(msg, ctx) do
    if text(msg) == "", do: MessageText.describe(msg, ctx)
  end

  # The message a row's heart votes on: the thread root for threads
  # (counts aggregate the whole thread), the message itself otherwise.
  # Contact rows have no vote target.
  defp like_target(%{kind: :thread, root_key: key}) when is_binary(key), do: key
  defp like_target(%{kind: :thread, msg: msg}), do: msg["key"]
  defp like_target(%{kind: :post, msg: msg}), do: msg["key"]
  defp like_target(_row), do: nil

  defp vote_target_label(msg, ctx) do
    case content(msg)["link"] do
      link when is_binary(link) ->
        case Map.get(ctx.index, link) do
          nil -> "an older message"
          author -> "#{Ident.display_name(author, ctx)}'s message"
        end

      _ ->
        "a message"
    end
  end

  # Each message type's sentence lives in HighWireWeb.MessageText, shared
  # with the thread page — a block reads the same wherever it appears.

  defp format_ts(ts) when is_integer(ts) do
    {:ok, dt} = DateTime.from_unix(ts, :millisecond)
    Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
  end

  defp format_ts(_), do: ""

  # A result snippet is a three-line window (at text-sm in the reading
  # column) centred on the first match, ellipsised wherever the text
  # continues. Whitespace collapses first so a snippet cannot sprawl to
  # however many lines the original post used.
  @snippet_chars 200
  @snippet_lead 100
  # How far either cut edge may reach to finish the word it landed in.
  @snippet_snap 30

  defp snippet_hit(nil, _q), do: ""

  defp snippet_hit(text, q) when is_binary(text) do
    t = text |> String.trim() |> String.replace(~r/\s+/u, " ")
    total = String.length(t)

    if total <= @snippet_chars do
      t
    else
      at =
        case snippet_offset(t, q) do
          nil -> 0
          byte -> String.length(binary_part(t, 0, byte))
        end

      cut = min(max(at - @snippet_lead, 0), total - @snippet_chars)
      more? = cut + @snippet_chars < total
      first = if cut > 0, do: snap_open(t, cut), else: 0
      last = if more?, do: snap_closed(t, cut + @snippet_chars), else: total

      prefix = if first > 0, do: "…", else: ""
      suffix = if last < total, do: "…", else: ""
      prefix <> String.slice(t, first, last - first) <> suffix
    end
  end

  # The window edges are chosen by character count, so they land inside
  # words. Reach out to complete the first and last word rather than serve
  # a fragment ("…ure ~dtBy is supposed") — but only within a word's
  # length: an unbroken run longer than the cap (URL, hash, stuck
  # keyboard) is left cut, because it is not a word a reader expects to
  # see finished.
  defp snap_open(t, idx) do
    if word_char?(t, idx) do
      start = word_start(t, idx)
      if idx - start <= @snippet_snap, do: start, else: idx
    else
      idx
    end
  end

  defp snap_closed(t, idx) do
    if word_char?(t, idx) do
      stop = word_stop(t, idx)
      if stop - idx <= @snippet_snap, do: stop, else: idx
    else
      idx
    end
  end

  defp word_char?(t, idx) do
    case String.at(t, idx) do
      nil -> false
      " " -> false
      _ -> true
    end
  end

  defp word_start(t, idx) do
    before = String.slice(t, 0, idx)

    case Regex.run(~r/\S+$/u, before, return: :index) do
      [{start, _len}] -> String.length(binary_part(before, 0, start))
      _ -> idx
    end
  end

  defp word_stop(t, idx) do
    rest = String.slice(t, idx, String.length(t) - idx)

    case Regex.run(~r/\A\S+/u, rest, return: :index) do
      [{0, len}] -> idx + String.length(binary_part(rest, 0, len))
      _ -> idx
    end
  end

  # First match of q in text, as a byte offset (case-insensitive, and the
  # query is escaped — it is user input). nil when the post only matched
  # on its author, in which case the snippet opens the post instead.
  # The query's fields name a feed or a channel rather than words in the
  # post, so the window centres on the first query word the text carries.
  defp snippet_offset(text, q) do
    q
    |> SearchQuery.parse()
    |> Map.fetch!(:words)
    |> Enum.find_value(&query_offset(text, &1))
  end

  defp query_offset(text, q) do
    case Regex.run(~r/#{Regex.escape(q)}/iu, text, return: :index) do
      [{start, _len}] -> start
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
