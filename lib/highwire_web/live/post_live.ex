defmodule HighWireWeb.PostLive do
  @moduledoc """
  The post viewer: one message and its full thread, unforeshortened —
  no line clamp, every reply in causal order (through
  `HighWire.Timeline.post/1`, which unboxes private messages and falls
  back to the local window).

  The path segment is the message id as url-safe base64, because raw
  message ids contain "/" and cannot ride in a route as-is. That segment
  names the message the reader asked for, so a reply opened from the
  feed is brought into view instead of the thread it belongs to.
  """

  use HighWireWeb, :live_view

  require Logger

  alias HighWire.Avatar, as: Ident
  alias HighWire.Blob
  alias HighWire.Drafts
  alias HighWire.Markdown
  alias HighWire.SSB.Profile
  alias HighWire.SSB.Relations
  alias HighWire.Timeline
  alias HighWireWeb.Components.Avatar
  alias HighWireWeb.Components.Heart
  alias HighWireWeb.Components.Likers
  alias HighWireWeb.Components.{Mentions, Nav, Relationship, Shell}
  alias HighWireWeb.MessageText

  import HighWireWeb.Components.Time, only: [age: 1]

  # An unfinished thread read is asked again on a timer. Waiting for a
  # broadcast is not enough: a publish broadcasts once, and a quiet feed
  # may say nothing more for hours, so the reader's own answer could stay
  # hidden behind the thread we kept. The delay doubles, so a read that
  # never finishes (a reply whose parent the store cannot produce) is a
  # slow poll rather than a spin, and a finished read starts it over.
  @thread_retry_ms 250
  @thread_retry_max_ms 30_000

  # While a reply this page published is still missing, the wait grows by a
  # small step and stops at one second: the engine folds a reply in within
  # seconds, and a gap that doubled to half a minute would hold the answer
  # back as long as the wait. The page looks for it a few times a second
  # at first and never waits longer than a second.
  @sent_retry_step_ms 250
  @sent_retry_max_ms 1_000

  # A reply this page published is held until a thread read carries it, but
  # not for the page's whole life: an answer the store never produces would
  # otherwise leave the page asking on its slow timer forever. Three minutes
  # covers the retry climbing to its ceiling and the reads that follow; past
  # that the read's own answer stands.
  @sent_hold_ms 180_000

  # A publish that the store has not answered after this long says so: a
  # slow store keeps the reply in the box, and a wait with one unchanging
  # line reads as a page that stopped working.
  @reply_slow_ms 4_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(HighWire.PubSub, Timeline.topic())

    {:ok,
     socket
     |> assign(
       page_title: "Post",
       root: nil,
       replies: [],
       not_found: false,
       profiles: %{},
       like_counts: %{},
       likes_by: %{},
       my_likes: [],
       self_id: nil,
       status: :disabled,
       raw_key: nil,
       focus_key: nil,
       reply_body: "",
       reply_error: nil,
       reply_pending: false,
       reply_slow: false,
       reply_key: nil,
       reply_focus: false,
       reply_sent: nil,
       sent_keys: [],
       sent_since: nil,
       like_pending: MapSet.new(),
       like_error: nil,
       mention_suggestions: [],
       relationships: %{},
       thread_sig: nil,
       thread_retry: nil,
       thread_retry_ms: @thread_retry_ms,
       blob_rev: 0,
       asked_blobs: MapSet.new()
     )}
  end

  @impl true
  def handle_params(%{"key" => key}, _uri, socket) do
    case Base.url_decode64(key, padding: false) do
      {:ok, raw} when is_binary(raw) ->
        # A reply this page published belongs to the thread it answered;
        # arriving somewhere else starts the page with nothing to keep.
        {:noreply,
         socket
         |> assign(sent_keys: [], sent_since: nil, reply_focus: false)
         |> load(raw)
         |> restore_reply(raw)}

      :error ->
        {:noreply, push_navigate(socket, to: "/")}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, push_navigate(socket, to: "/")}
  end

  @impl true
  def handle_info({Timeline, :updated, payload}, socket) do
    socket =
      assign(socket,
        blob_rev: Map.get(payload, :blob_rev, 0),
        # Accumulate, as the timeline does: a finalize evicts profile ids
        # outside its window from the payload, and this view must not drop
        # avatars it has already shown over a transient.
        profiles: Map.merge(socket.assigns.profiles, Map.get(payload, :profiles, %{})),
        like_counts: Map.get(payload, :like_counts, socket.assigns.like_counts),
        likes_by: Map.get(payload, :likes_by, socket.assigns.likes_by),
        my_likes: Map.get(payload, :my_likes, socket.assigns.my_likes),
        self_id: Map.get(payload, :self_id, socket.assigns.self_id)
      )

    # A broadcast that leaves this conversation alone is the feed moving:
    # re-reading the thread for it costs a `get` and a thread stream on
    # every reload, which is what made a busy network feel like a slow
    # page. Only a change the page would draw re-reads it.
    if thread_sig(payload, socket.assigns.root, socket.assigns.replies) ==
         socket.assigns.thread_sig do
      {:noreply, socket}
    else
      # Re-read the thread so a reply or like we just published appears
      # without a navigation — fetch_post scans the in-memory window.
      {:noreply, reload(socket)}
    end
  end

  # The reply runs beside the view, so the thread keeps rendering while
  # the engine takes it. The press has already been shown the box in
  # flight, and this answer is the one that says whether it went out.
  def handle_info({:reply_done, result}, socket) do
    socket =
      case result do
        {:ok, key} ->
          # What went out, so its own late echo can be told from a draft.
          sent = String.trim(socket.assigns.reply_body)

          # The publish's own broadcast can beat the engine's thread view:
          # a read taken then does not carry this reply, and the next feed
          # reload may match the payload already sent, so nothing reads the
          # thread again. Read it here with the key remembered, so a read
          # that is still behind keeps the thread and retries until it
          # carries the reply.
          socket
          |> assign(
            reply_body: "",
            reply_error: nil,
            reply_key: nil,
            reply_focus: false,
            reply_sent: sent
          )
          |> remember_sent(key)
          |> clear_reply()
          |> reload()

        {:error, reason} ->
          assign(socket, reply_error: reply_error(reason))
      end

    {:noreply, assign(socket, reply_pending: false, reply_slow: false)}
  end

  # The wait has run long enough to say why: the store is slow, and the
  # reply is still going out. The box stays held and read-only. A timer
  # that fires after the answer leaves the note off, and the next press
  # clears it again.
  def handle_info(:reply_slow, socket) do
    {:noreply, assign(socket, reply_slow: socket.assigns.reply_pending)}
  end

  # The like itself, behind the filled pill, runs beside the view. A
  # refusal re-reads the thread so the heart goes back to what the store
  # holds, and says so under the post: a like that undid itself in
  # silence reads as a press that did nothing.
  def handle_info({:like_done, key, result}, socket) do
    socket = update(socket, :like_pending, &MapSet.delete(&1, key))

    case result do
      {:error, reason} ->
        Logger.warning("post: like publish failed: #{inspect(reason)}")
        socket = reload(socket)
        {:noreply, assign(socket, :like_error, like_error(reason))}

      _ok ->
        {:noreply, socket}
    end
  end

  # The read we kept a thread for, asked again.
  def handle_info(:retry_thread, socket) do
    {:noreply, socket |> assign(thread_retry: nil) |> reload()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp reload(%{assigns: %{raw_key: nil}} = socket), do: socket

  defp reload(socket), do: load(socket, socket.assigns.raw_key)

  defp load(socket, raw_key) do
    {status, payload} = Timeline.snapshot()
    # The replies this page sent ride along: the engine acks a publish
    # before its thread view has folded the reply in, so the read can
    # answer short of the answer the reader just sent.
    post = Timeline.post(raw_key, socket.assigns.sent_keys)
    socket = settle_sent(socket, post)
    {root, replies, not_found, retry?} = thread(post, socket.assigns)
    relationships = relationships(payload, root, replies)

    socket
    |> assign(
      raw_key: raw_key,
      status: status,
      root: root,
      replies: replies,
      not_found: not_found,
      # A picked reply that is no longer in the thread has nothing left
      # to answer, so the composer goes back to the thread root.
      reply_key: live_reply_key(socket.assigns.reply_key, replies),
      # Which message of this thread the path named, so the anchor that
      # carries the landing hook is rendered on it and nowhere else.
      focus_key: post && post.focus,
      # Same accumulate as handle_info — snapshot payloads evict the same
      # way broadcasts do, and a reload here must not undo a fill-in. The
      # disk read model seeds the ids this thread shows, so a page opened
      # straight after a restart draws names before the engine answers.
      profiles:
        rendered_ids(%{root: root, replies: replies}, Map.get(payload, :likes_by, %{}))
        |> Profile.payload_profiles()
        |> Map.merge(Map.get(payload, :profiles, %{}))
        |> Map.merge(Map.get(socket.assigns, :profiles, %{})),
      like_counts: Map.get(payload, :like_counts, %{}),
      likes_by: Map.get(payload, :likes_by, %{}),
      my_likes: Map.get(payload, :my_likes, []),
      self_id: Map.get(payload, :self_id),
      relationships: relationships,
      # Recomputed even for a thread we kept: the signature is built from
      # the messages on screen, so a new reply in the payload is news and
      # a broadcast that touches none of them is not.
      thread_sig: thread_sig(payload, root, replies),
      blob_rev: Map.get(payload, :blob_rev, 0)
    )
    |> request_missing_profiles()
    |> retry_unfinished_read(retry?)
    |> want_blobs()
  end

  # A thread can sit outside the feed window, so its own body and replies
  # ask for the blobs they name. Each ref is asked once for this view, so
  # reloads and broadcasts do not ask again while the bytes are on their
  # way. The engine keeps each want; this set lives only in the view.
  defp want_blobs(socket) do
    refs =
      [socket.assigns.root | socket.assigns.replies]
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(&Blob.refs_in(text(&1)))
      |> Enum.uniq()

    new = Enum.reject(refs, &MapSet.member?(socket.assigns.asked_blobs, &1))

    if new == [] do
      socket
    else
      Timeline.want_blobs(new)
      assign(socket, :asked_blobs, MapSet.union(socket.assigns.asked_blobs, MapSet.new(new)))
    end
  end

  defp retry_unfinished_read(socket, true) do
    if socket.assigns.thread_retry do
      socket
    else
      delay = socket.assigns.thread_retry_ms
      timer = Process.send_after(self(), :retry_thread, delay)

      assign(socket,
        thread_retry: timer,
        thread_retry_ms: next_retry_ms(delay, socket.assigns.sent_keys)
      )
    end
  end

  defp retry_unfinished_read(socket, false) do
    if timer = socket.assigns.thread_retry, do: Process.cancel_timer(timer)

    assign(socket, thread_retry: nil, thread_retry_ms: @thread_retry_ms)
  end

  # A reply this page sent and the reads keep missing is looked for often:
  # the wait steps up by a quarter second to a one-second ceiling. With
  # nothing sent, the wait doubles to its own ceiling, so a read that never
  # finishes stays a slow poll.
  defp next_retry_ms(delay, []), do: min(delay * 2, @thread_retry_max_ms)
  defp next_retry_ms(delay, _sent), do: min(delay + @sent_retry_step_ms, @sent_retry_max_ms)

  # Timeline.post/1 answers nil both for a key the local store does not
  # hold and for a fetch that failed — its call has a hard timeout and
  # the engine restarts on a store switch or a sidecar bounce. Only the
  # first is news: blanking a thread already on screen because a call
  # timed out reads as "this post was deleted", and a reload here runs
  # on every broadcast. So a nil keeps what we are showing, and
  # not-found stands only when there is nothing to keep.
  def thread(nil, %{root: root} = assigns) when not is_nil(root) do
    {root, Map.get(assigns, :replies, []), false, true}
  end

  def thread(nil, _assigns), do: {nil, [], true, false}

  # A read that carries every reply this page sent is the thread, whether
  # or not the engine's view finished: the answer is on the page at once,
  # not behind a timer that waits for the view to fold it in.
  #
  # A page that shows a thread keeps it, and asks again, for two reads:
  # one short of a reply this page sent, which would take the reader's own
  # answer off the page, and one that names another root, which would
  # rebase the page on a key the reader did not open.
  #
  # Public (with @doc false) for direct tests: the decision is pure, and
  # the engine's thread read cannot be made to answer short under test.
  @doc false
  def thread(post, assigns) do
    root = Map.get(assigns, :root)
    replies = post.replies || []
    short? = missing_sent?(replies, assigns)

    if not is_nil(root) and (short? or other_root?(post.root, root)) do
      {root, Map.get(assigns, :replies, []), false, true}
    else
      {post.root, replies, false, short?}
    end
  end

  # A root walk the engine could not finish answers with the message the
  # path named, so a read can name another root: drawing it would swap
  # the thread under the reader.
  defp other_root?(read_root, drawn_root), do: read_root["key"] != drawn_root["key"]

  # A reply this page published that the read has not carried yet.
  defp missing_sent?(replies, assigns) do
    keys = MapSet.new(replies, & &1["key"])
    Enum.any?(Map.get(assigns, :sent_keys, []), &(not MapSet.member?(keys, &1)))
  end

  # The key of the reply the engine took, so a read that comes back without
  # it is not drawn over the thread (see thread/2). The hold runs from the
  # oldest reply still waited on: a fresh answer does not buy time for an
  # older one the reads keep missing.
  defp remember_sent(socket, key) when is_binary(key) do
    since =
      if socket.assigns.sent_keys == [],
        do: now(),
        else: socket.assigns.sent_since || now()

    socket
    |> update(:sent_keys, &[key | &1])
    |> assign(sent_since: since)
  end

  defp remember_sent(socket, _key), do: socket

  # What the page is still waiting on after this read: a reply the read
  # carried is answered, and everything held is let go once its hold runs
  # out, so a complete read is drawn as it comes rather than held behind an
  # answer the store does not have.
  defp settle_sent(socket, post) do
    held = socket.assigns.sent_keys

    keys =
      cond do
        held == [] -> []
        expired?(socket) -> []
        true -> Enum.reject(held, &carried?(post, &1))
      end

    if keys == held do
      socket
    else
      assign(socket,
        sent_keys: keys,
        sent_since: if(keys == [], do: nil, else: socket.assigns.sent_since)
      )
    end
  end

  defp expired?(%{assigns: %{sent_since: nil}}), do: false
  defp expired?(socket), do: now() - socket.assigns.sent_since >= @sent_hold_ms

  defp carried?(post, key) do
    replies = if is_map(post), do: Map.get(post, :replies) || [], else: []
    Enum.any?(replies, &(&1["key"] == key))
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The reader's standing with everyone this thread shows. One read of the
  # store's incoming edges for the whole page, the same trade the feed
  # makes: a byline is a map lookup, not a question to the store.
  defp relationships(payload, root, replies) do
    ids =
      [if(is_map(root), do: author_of(root)) | Enum.map(replies, &author_of/1)]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    Relations.standings(ids,
      self_id: Map.get(payload, :self_id),
      follows: Map.get(payload, :follows, []),
      blocked: Map.get(payload, :blocked, [])
    )
  end

  defp standing(relationships, id), do: Map.get(relationships, id)

  # What a payload says about this thread: the messages the page draws,
  # the likes on them, and the reader's standing with the people in it.
  # A broadcast that leaves all of this as it was only moved the feed.
  defp thread_sig(payload, root, replies) do
    keys = thread_keys(root, replies)
    root_key = if is_map(root), do: root["key"]
    window = Map.get(payload, :messages, [])

    messages =
      for msg <- window,
          is_binary(msg["key"]),
          MapSet.member?(keys, msg["key"]) or answers_thread?(msg, keys, root_key),
          do: {msg["key"], ts(msg)}

    mine = MapSet.to_list(keys)
    likes = Map.take(Map.get(payload, :like_counts, %{}), mine)

    likers =
      Map.new(Map.take(Map.get(payload, :likes_by, %{}), mine), fn {key, ids} ->
        {key, if(is_list(ids), do: Enum.sort(ids), else: ids)}
      end)

    my_likes = Enum.filter(Map.get(payload, :my_likes, []), &MapSet.member?(keys, &1))
    follows = Enum.filter(Map.get(payload, :follows, []), &MapSet.member?(keys, &1))
    blocked = Enum.filter(Map.get(payload, :blocked, []), &MapSet.member?(keys, &1))

    {Enum.sort(messages), likes, likers, Enum.sort(my_likes), Enum.sort(follows),
     Enum.sort(blocked)}
  end

  defp thread_keys(root, replies) do
    [if(is_map(root), do: root["key"]) | Enum.map(replies, & &1["key"])]
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  # A message belongs to the thread when it answers the root, names it as
  # its fork, or answers a message already on the page — the shapes a
  # reply arrives in, whether or not the page has seated it yet.
  defp answers_thread?(msg, keys, root_key) do
    c = content(msg)

    (is_binary(root_key) and (c["root"] == root_key or c["fork"] == root_key)) or
      (is_binary(c["root"]) and MapSet.member?(keys, c["root"]))
  end

  # The message the reader asked for carries the hook that brings it into
  # view, so the landing stays with the element: the browser scrolls when
  # that message enters the document, whether it is there in the first
  # render or arrives with a later one. An event pushed from
  # handle_params could not do this — mount is pruned before the first
  # render, and the event would ride no diff at all.
  defp focus_hook(key, focus_key), do: if(key == focus_key, do: "LandOn", else: nil)

  # One message's place on this page: url-safe base64 of its key, the
  # encoding the route takes — message ids carry "/" and "=", neither of
  # which belongs in an id, and a url-safe base64 string survives being
  # used as a selector.
  #
  # The root and every reply would otherwise share a single selector form
  # ("msg-<key>"), so a thread whose root is also listed among its replies
  # would render the same id twice. Prefix them so each id is globally
  # unique: the root is "msg-root-<key>", each reply is
  # "msg-reply-<key>". The JS that scrolls a message into view on arrival
  # reads both forms.
  defp message_dom_id(key, :root) when is_binary(key),
    do: "msg-root-" <> Base.url_encode64(key, padding: false)

  defp message_dom_id(key, :reply) when is_binary(key),
    do: "msg-reply-" <> Base.url_encode64(key, padding: false)

  defp message_dom_id(_key, _which), do: nil

  # Whatever this thread renders that no payload ever shipped a profile
  # for goes back to the Timeline as an ensure — the same contract the
  # timeline's cursor pages use. The window payload only covers followed
  # feeds' threads, so a thread with an unfollowed author (or a liker
  # outside the window) would otherwise sit on identicons and short ids.
  defp request_missing_profiles(socket) do
    known = Map.get(socket.assigns, :profiles, %{})
    likes_by = Map.get(socket.assigns, :likes_by, %{})

    missing =
      socket.assigns
      |> rendered_ids(likes_by)
      |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "@")))
      |> Enum.reject(&Map.has_key?(known, &1))
      |> Enum.uniq()

    if missing != [] do
      Timeline.ensure_profiles(missing)
    end

    socket
  end

  # Every identity this page puts on screen: the root author, the reply
  # authors (also the rail's avatars), and the liker tiles under each
  # message.
  defp rendered_ids(%{root: root, replies: replies}, likes_by) when is_map(root) do
    [author_of(root) | Enum.map(replies, &author_of/1)] ++
      Map.get(likes_by, root["key"], []) ++
      Enum.flat_map(replies, &Map.get(likes_by, &1["key"], []))
  end

  defp rendered_ids(_assigns, _likes_by), do: []

  # -- events ------------------------------------------------------------

  @impl true
  def handle_event("reply-draft", %{"body" => body}, socket) do
    if echo?(socket, body) do
      # The change event the press's blur leaves behind lands after the
      # reply went out, still carrying the text that was just sent.
      # Writing it back would refill the cleared box and keep the draft
      # the publish dropped, so the one echo of the sent body is dropped
      # instead. Once dropped the guard is spent: the same words typed
      # again are a new draft.
      {:noreply, assign(socket, reply_sent: nil)}
    else
      {:noreply, socket |> assign(reply_body: body) |> save_reply()}
    end
  end

  # Picking the message a reply answers: the pick is held as the branch
  # the next reply names, and shown in the composer so who is being
  # answered is never in doubt.
  def handle_event("reply-to", %{"key" => key}, socket) when is_binary(key) do
    cond do
      socket.assigns.reply_pending ->
        {:noreply, socket}

      reply_in_thread?(socket.assigns.replies, key) ->
        {:noreply,
         socket
         |> assign(reply_key: key, reply_focus: true, mention_suggestions: [])
         |> save_reply()}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("reply-root", _params, socket) do
    {:noreply, socket |> assign(reply_key: nil, reply_focus: false) |> save_reply()}
  end

  def handle_event("reply", params, socket) do
    root = socket.assigns.root
    body = params |> posted_body(socket.assigns.reply_body) |> String.trim()

    cond do
      root == nil ->
        {:noreply, socket}

      body == "" ->
        {:noreply, assign(socket, reply_error: "Nothing to reply.")}

      socket.assigns.status == :disabled ->
        {:noreply, assign(socket, reply_error: "Replying is turned off in this configuration.")}

      not is_binary(socket.assigns.self_id) ->
        {:noreply, assign(socket, reply_error: "Still connecting. Try again in a moment.")}

      socket.assigns.reply_pending ->
        {:noreply, socket}

      true ->
        {:noreply, reply_now(socket, root, body)}
    end
  end

  # The press is answered by the pill filling, and the publish runs beside
  # the view: the pill holds down while it runs, so a second press is a
  # duplicate rather than a second like, and a slow store cannot hold the
  # page.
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

      start_like(socket, key, liked?)

      {:noreply, socket}
    end
  end

  def handle_event("mention-query", %{"q" => q}, socket) when is_binary(q) do
    {:noreply, assign(socket, :mention_suggestions, mention_candidates(socket, q))}
  end

  def handle_event("mention-close", _params, socket) do
    {:noreply, assign(socket, :mention_suggestions, [])}
  end

  # The press is answered by the button taking the hold, and the
  # publish waits behind it: the render that goes out now carries
  # "Replying…" with the button dead under it, so the answer is on its
  # way while the thread keeps answering.
  defp reply_now(socket, root, body) do
    # The box now holds exactly what went out: the debounced draft can
    # still be a keystroke behind the text the form posted, and this is
    # what the answer and the sent-body guard both read.
    socket = assign(socket, reply_body: body)

    # A reply answers the picked reply when the composer was pointed at
    # one, and the thread root otherwise. `branch` names that message, so
    # every client reading the log nests the answer under the message it
    # answers. A private thread's reply is boxed for its participants so
    # the answer never leaves the box the thread arrived in. The root's
    # channel rides along, so a reply reads in the thread's channel
    # everywhere, not just here.
    key = root["key"]
    branch = reply_branch(socket.assigns)
    private? = private_thread?(root)
    recipients = private_recipients(socket)
    channel = content(root)["channel"]

    case check_recipients(private?, recipients) do
      {:ok, _} ->
        publish_reply(socket, {key, branch, body, recipients, channel}, private?)

      {:error, reason} ->
        assign(socket, reply_error: reply_error(reason))
    end
  end

  defp publish_reply(socket, {key, branch, body, recipients, channel}, private?) do
    view = self()

    Task.start(fn ->
      result =
        if private? do
          Timeline.reply_private(key, branch, body, recipients, channel)
        else
          Timeline.reply(key, branch, body, channel)
        end

      send(view, {:reply_done, result})
    end)

    Process.send_after(self(), :reply_slow, @reply_slow_ms)

    assign(socket, reply_pending: true, reply_slow: false)
  end

  # The thread decides where the vote goes, and that is settled at press
  # time: a reread under the publish cannot point it at another thread.
  defp start_like(socket, key, liked?) do
    view = self()
    private? = private_thread?(socket.assigns.root)
    recipients = private_recipients(socket)

    Task.start(fn ->
      result =
        cond do
          private? -> Timeline.like_private(key, recipients, if(liked?, do: 0, else: 1))
          liked? -> Timeline.unlike(key)
          true -> Timeline.like(key)
        end

      send(view, {:like_done, key, result})
    end)
  end

  defp reply_in_thread?(replies, key), do: Enum.any?(replies, &(&1["key"] == key))

  defp reply_to_name(nil, _replies, _profiles), do: nil

  defp reply_to_name(key, replies, profiles) do
    case Enum.find(replies, &(&1["key"] == key)) do
      nil -> nil
      msg -> Ident.display_name(author_of(msg), profiles)
    end
  end

  # The message a reply answers: the picked reply while it is still in
  # the thread, the root otherwise.
  defp reply_branch(assigns) do
    key = assigns.reply_key
    if key && reply_in_thread?(assigns.replies, key), do: key, else: assigns.root["key"]
  end

  # The picked reply while it is still in the thread. Public (with
  # @doc false) for direct tests: the page's focus comes from the engine's
  # thread read, which cannot be made to name a reply under test.
  @doc false
  def live_reply_key(nil, _replies), do: nil

  def live_reply_key(key, replies) do
    if reply_in_thread?(replies, key), do: key, else: nil
  end

  defp mention_candidates(socket, q) do
    profiles = Map.get(socket.assigns, :profiles, %{})
    Mentions.candidates(q, Map.keys(profiles), &Ident.display_name(&1, profiles))
  end

  # The reply box comes back the way the reader left it, branch and all:
  # a picked message is part of what they were writing. With no draft, it
  # answers the message the page opened at, as long as that message is
  # still here: a reader who arrived at a reply is looking at it.
  #
  # The target this arrival picks never asks for the composer's focus:
  # nothing was pressed, so the page leaves the reader where the landing
  # put them and does not open a keyboard.
  defp restore_reply(socket, raw_key) do
    if socket.assigns.reply_body == "" and is_binary(socket.assigns.self_id) do
      draft = Drafts.get(socket.assigns.self_id, Drafts.reply_key(raw_key))

      body =
        case draft do
          %{"body" => body} when is_binary(body) -> body
          _none -> socket.assigns.reply_body
        end

      socket
      |> assign(
        reply_body: body,
        reply_key: restored_reply_key(draft, socket.assigns.focus_key, socket.assigns.replies),
        reply_focus: false
      )
    else
      socket
    end
  end

  # The message the composer answers when the page arrives: the branch the
  # saved draft was written under, or, with no draft, the message the path
  # named. Either is dropped when it is no longer in the thread. Public
  # (with @doc false) for direct tests: the page's replies come from the
  # engine's thread read, which cannot be made to name them under test.
  @doc false
  def restored_reply_key(nil, focus_key, replies), do: live_reply_key(focus_key, replies)

  def restored_reply_key(draft, _focus_key, replies) when is_map(draft),
    do: live_reply_key(Map.get(draft, "branch"), replies)

  defp save_reply(socket) do
    with id when is_binary(id) <- socket.assigns.self_id,
         raw when is_binary(raw) <- socket.assigns.raw_key do
      Drafts.put(id, Drafts.reply_key(raw), %{
        "body" => socket.assigns.reply_body,
        "branch" => socket.assigns.reply_key
      })
    end

    socket
  end

  # The text the form posted. Typing and pressing Reply inside the
  # debounce window leaves the assigns holding an older copy, so the
  # press's own body wins; a page with no body field falls back to the
  # draft it already has.
  defp posted_body(%{"body" => body}, _draft) when is_binary(body), do: body

  defp posted_body(_params, draft), do: draft

  # Whether this draft is the one the reply just sent, arriving late.
  defp echo?(%{assigns: %{reply_sent: sent}}, body) when is_binary(sent),
    do: String.trim(body) == sent

  defp echo?(_socket, _body), do: false

  defp clear_reply(socket) do
    with id when is_binary(id) <- socket.assigns.self_id,
         raw when is_binary(raw) <- socket.assigns.raw_key do
      Drafts.clear(id, Drafts.reply_key(raw))
    end

    socket
  end

  defp reply_error(:offline), do: "Still connecting. Try again in a moment."

  # The store never answered. The message may still have been appended, so
  # this does not say the reply failed: the thread re-read says what landed.
  defp reply_error(:timeout) do
    "The store did not answer yet. Your reply may still go out. Look at the thread before you send it again."
  end

  # A dropped connection, answered at once: nothing says the reply
  # landed, so the thread is the place to look before sending again.
  defp reply_error(reason) when reason in [:closed, :peer_closed] do
    "The connection to the store dropped before it answered. Look at the thread before you send the reply again."
  end

  # An engine refusal arrives as the error it built: a map with a
  # "message". It sends two on publish — an encoded message over its
  # size cap, and a feed the store holds behind the network — so each
  # names what stopped it. Any other refusal shows the engine's own
  # words rather than a sentence that says nothing.
  defp reply_error(%{"message" => message}) when is_binary(message),
    do: refusal_note(message)

  defp reply_error(message) when is_binary(message), do: refusal_note(message)

  defp reply_error({:second_writer, path}),
    do:
      "Another client is still writing this feed from #{path}. Close it, or move that store aside, before replying."

  defp reply_error({:too_many_recipients, count, limit}),
    do: "A private message reaches #{limit} people; this thread has #{count}. Nothing was sent."

  defp reply_error(_reason), do: "Reply failed."

  defp refusal_note(message) do
    cond do
      String.contains?(message, "must not be larger") ->
        "This reply is too long for the store. Shorten it and send it again. Nothing was sent."

      String.contains?(message, "publishing is paused") ->
        "The store has not caught up with your feed. Publishing waits until it does. Nothing was sent."

      true ->
        message
    end
  end

  # A private reply that cannot reach every participant is refused at the
  # press, before anything is boxed: the composer says why and the draft
  # stays. A public reply has no such limit.
  defp check_recipients(false, _recipients), do: {:ok, nil}
  defp check_recipients(true, recipients), do: Timeline.private_recipients(recipients)

  # A like the engine refused is the one action here that undoes itself,
  # so it names what happened beside the thread it emptied.
  defp like_error(:offline),
    do: "That like didn't go through: not connected yet. Try again in a moment."

  defp like_error({:second_writer, path}),
    do: "That like didn't go through: another client is still writing this feed from #{path}."

  defp like_error({:too_many_recipients, count, limit}),
    do:
      "That like didn't go through: a private message reaches #{limit} people, and this thread has #{count} on it."

  defp like_error(_reason), do: "That like didn't go through. Try again."

  # A thread is private when its root arrived boxed; the badge already
  # keys off the same flag.
  defp private_thread?(%{"value" => %{"private" => true}}), do: true
  defp private_thread?(_), do: false

  # Everyone a private reply in this thread must reach: the root author,
  # the reply authors, and self — the participants a box should carry.
  # A thread larger than one box is refused rather than trimmed, so no
  # participant is silently left out of the answer.
  defp private_recipients(socket) do
    root = socket.assigns.root
    replies = Map.get(socket.assigns, :replies, [])

    [author_of(root)]
    |> Kernel.++([socket.assigns.self_id])
    |> Kernel.++(Enum.map(replies, &author_of/1))
    |> Enum.filter(&feed_id?/1)
    |> Enum.uniq()
  end

  # A recipient must be a real feed id; `author_of/1` answers "" for a
  # message with no author on it, which is not one.
  defp feed_id?(<<"@", _::binary>> = id), do: String.ends_with?(id, ".ed25519")
  defp feed_id?(_), do: false

  defp liked?(assigns, key), do: key in assigns.my_likes

  attr :msg, :map, required: true
  attr :profiles, :map, required: true
  attr :rev, :any, default: nil
  attr :class, :string, default: "mt-1.5"
  attr :relationships, :map, default: %{}

  # A message that says nothing in words still said something — a block,
  # a follow, a like — and reads as a sentence here instead of leaving a
  # blank body under the byline. When the sentence names a feed (a contact
  # edit), that feed rides along as a chip with its own avatar, linking
  # through to the profile — where the reader can look them over and block
  # them for themselves.
  #
  # A div, not a p: the chip carries the avatar component's own div, and a
  # div inside a p makes the HTML parser close the p — which drops the
  # chip (avatar and name) out of the sentence entirely. The timeline's
  # contact row learned the same lesson.
  defp message_line(assigns) do
    ~H"""
    <div class={["text-sm italic text-sub", @class]}>
      <%= case MessageText.contact_edit(@msg) do %>
        <% nil -> %>
          {MessageText.describe(@msg, %{profiles: @profiles})}
        <% {verb, id, name} -> %>
          {verb}
          <span class="ml-1 inline-flex items-center gap-1.5 align-middle">
            <.link
              :if={href = profile_href(id)}
              navigate={href}
              class="inline-flex items-center gap-1.5 not-italic text-ink hover:underline"
            >
              <Avatar.avatar
                id={id}
                size={16}
                image={image_of(id, @profiles)}
                rev={@rev}
              />
              <span>{name || Ident.display_name(id, @profiles)}</span>
            </.link>
            <span :if={profile_href(id) == nil} class="not-italic text-ink">
              {name || Ident.display_name(id, @profiles)}
            </span>
            <Relationship.badge standing={Map.get(@relationships, id)} />
          </span>
      <% end %>
    </div>
    """
  end

  # -- message helpers (the timeline's, kept local as on the profile page) --

  defp content(msg) do
    case msg do
      %{"value" => %{"content" => c}} when is_map(c) -> c
      _ -> %{}
    end
  end

  defp text(msg), do: content(msg)["text"] || ""
  # A real message carries its author's feed id — a key — so it always has
  # a name. A row with no author on it names nobody rather than inventing
  # an unknown feed.
  defp author_of(msg), do: msg["value"]["author"] || ""

  defp ts(msg) do
    case msg["value"]["timestamp"] do
      t when is_number(t) -> round(t)
      _ -> 0
    end
  end

  defp image_of(id, %{profiles: profiles}), do: image_of(id, profiles)

  defp image_of(id, profiles) when is_map(profiles) do
    case profiles do
      %{^id => %{image: image}} -> image
      _ -> nil
    end
  end

  defp image_of(_id, _profiles), do: nil

  defp profile_href("@" <> _ = id), do: "/profile?id=" <> URI.encode_www_form(id)
  defp profile_href(_id), do: nil

  @impl true
  def render(assigns) do
    likes = if assigns.root, do: Map.get(assigns.like_counts, assigns.root["key"], 0), else: 0
    root_liked = is_map(assigns.root) and liked?(assigns, assigns.root["key"])

    root_likers =
      if assigns.root, do: Map.get(assigns.likes_by, assigns.root["key"], []), else: []

    participants =
      case assigns.root do
        nil -> []
        root -> Enum.uniq([author_of(root) | Enum.map(assigns.replies, &author_of/1)])
      end

    # The landing reads this mark (see landScroll in app.js): the last
    # reply, or the root itself when the thread has none — the point the
    # scroll must never travel past.
    thread_end_key =
      case {assigns.root, assigns.replies} do
        {nil, _} -> nil
        {root, []} -> root["key"]
        {_, replies} -> List.last(replies)["key"]
      end

    assigns =
      assign(assigns,
        likes: likes,
        reply_count: Timeline.reply_count(assigns.replies),
        root_liked: root_liked,
        root_likers: root_likers,
        participants: participants,
        thread_end_key: thread_end_key,
        reply_to_name: reply_to_name(assigns.reply_key, assigns.replies, assigns.profiles)
      )

    ~H"""
    <Shell.app gossip={@gossip}>
      <:rail>
        <Nav.rail_label>In this thread</Nav.rail_label>

        <div :if={@root}>
          <Nav.rail_link
            :for={who <- @participants}
            navigate={profile_href(who)}
            title={who}
          >
            <Avatar.avatar
              id={who}
              size={16}
              image={image_of(who, @profiles)}
              rev={@blob_rev}
            />
            <span class="min-w-0 truncate">{Ident.display_name(who, @profiles)}</span>
            <Relationship.badge standing={standing(@relationships, who)} class="ml-auto" />
          </Nav.rail_link>

          <p class="px-4 pt-3 text-xs text-faint">
            {Timeline.reply_summary(@reply_count)}
          </p>
        </div>

        <p :if={@root == nil} class="px-4 pb-4 text-xs italic text-faint">
          Nothing loaded. This message may not have arrived yet.
        </p>
      </:rail>
      <%!-- Positioned so the absolutely placed, visually hidden labels
      inside the composer anchor to this scrolling column. Anchored to
      the document instead, one of them would sit at the thread's full
      height and stretch the page past the window. --%>
      <section class="relative flex-1 overflow-y-auto">
        <div class="mx-auto max-w-2xl px-6 py-6">
          <div :if={@not_found} class="text-sm text-dim">
            That message hasn't arrived yet.
          </div>

          <div :if={@root}>
            <article
              id={message_dom_id(@root["key"], :root)}
              phx-hook={focus_hook(@root["key"], @focus_key)}
              data-thread-end={@root["key"] == @thread_end_key}
              class="border-b border-edge pb-6"
            >
              <div class="flex items-start gap-3">
                <Avatar.face
                  id={author_of(@root)}
                  profiles={@profiles}
                  rev={@blob_rev}
                  size={48}
                  class="mt-0.5"
                />
                <div class="min-w-0 flex-1">
                  <div class="flex items-baseline gap-2">
                    <span class="font-semibold text-paper">
                      <.link
                        :if={href = profile_href(author_of(@root))}
                        navigate={href}
                        class="hover:underline"
                      >
                        {Ident.display_name(author_of(@root), @profiles)}
                      </.link>
                      <span :if={profile_href(author_of(@root)) == nil}>
                        {Ident.display_name(author_of(@root), @profiles)}
                      </span>
                    </span>
                    <Relationship.badge standing={standing(@relationships, author_of(@root))} />
                    <span class="text-xs text-faint"><.age ts={ts(@root)} /></span>
                    <span
                      :if={@root["value"]["private"]}
                      class="rounded border border-edge px-1 text-[10px] uppercase text-faint"
                    >
                      private
                    </span>
                    <span
                      :if={ch = content(@root)["channel"]}
                      class="text-xs text-accent"
                    >
                      #{ch}
                    </span>
                  </div>

                  <%!-- The full key is the URL of this page; on the
                  page itself a nine-character stub plus a hover title
                  identifies the post without a wall of base64 between
                  the byline and the body. --%>
                  <p class="mt-1 font-mono text-[11px] text-faint" title={@root["key"]}>
                    {Ident.short_id(@root["key"] || "")}
                  </p>

                  <div :if={text(@root) != ""} class="md-body mt-3 text-sm text-ink">
                    {raw(Markdown.to_html(text(@root), blob_rev: @blob_rev))}
                  </div>

                  <%!-- A root with no body of its own still says what it
                  did — see message_line/1. --%>
                  <.message_line
                    :if={text(@root) == ""}
                    msg={@root}
                    profiles={@profiles}
                    rev={@blob_rev}
                    relationships={@relationships}
                    class="mt-3"
                  />

                  <div class="mt-3 flex gap-4 text-xs text-dim">
                    <span :if={@reply_count > 0}>
                      {Timeline.reply_summary(@reply_count)}
                    </span>
                    <%!-- A wrap, so a post the whole crowd liked adds
                    lines under it rather than running the row past the
                    edge of the page. --%>
                    <div class="flex flex-wrap items-center gap-1.5">
                      <Heart.pill
                        key={@root["key"]}
                        liked={@root_liked}
                        pending={MapSet.member?(@like_pending, @root["key"])}
                      />
                      <%!-- Everyone who liked it, each linking through to
                      their profile — the faces are the count. --%>
                      <Likers.chips ids={@root_likers} profiles={@profiles} rev={@blob_rev} />
                    </div>
                  </div>
                </div>
              </div>
            </article>

            <%!-- The one action here that undoes itself also says so:
            the pill fills on the press, and a refusal empties it with
            this line under the post. --%>
            <p :if={@like_error} role="alert" class="mt-3 text-xs text-bad">
              {@like_error}
            </p>

            <h2
              :if={@replies != []}
              class="mt-6 text-sm font-semibold uppercase tracking-wide text-sub"
            >
              Replies
            </h2>

            <div
              :for={reply <- @replies}
              id={message_dom_id(reply["key"], :reply)}
              phx-hook={focus_hook(reply["key"], @focus_key)}
              data-thread-end={reply["key"] == @thread_end_key}
              class="reply-indent flex gap-3 border-b border-edge-soft py-4"
              style={"--reply-depth: #{reply[:thread_depth] || 0}"}
            >
              <Avatar.face
                id={author_of(reply)}
                profiles={@profiles}
                rev={@blob_rev}
                size={32}
                class="mt-0.5"
              />
              <div class="min-w-0 flex-1">
                <div class="flex items-baseline gap-2">
                  <span class="text-sm font-semibold text-paper">
                    <.link
                      :if={href = profile_href(author_of(reply))}
                      navigate={href}
                      class="hover:underline"
                    >
                      {Ident.display_name(author_of(reply), @profiles)}
                    </.link>
                    <span :if={profile_href(author_of(reply)) == nil}>
                      {Ident.display_name(author_of(reply), @profiles)}
                    </span>
                  </span>
                  <Relationship.badge standing={standing(@relationships, author_of(reply))} />
                  <span class="text-xs text-faint"><.age ts={ts(reply)} /></span>
                  <span
                    :if={reply["value"]["private"]}
                    class="rounded border border-edge px-1 text-[10px] uppercase text-faint"
                  >
                    private
                  </span>
                </div>

                <div :if={text(reply) != ""} class="md-body mt-1.5 text-sm text-ink">
                  {raw(Markdown.to_html(text(reply), blob_rev: @blob_rev))}
                </div>

                <.message_line
                  :if={text(reply) == ""}
                  msg={reply}
                  profiles={@profiles}
                  rev={@blob_rev}
                  relationships={@relationships}
                />

                <%!-- A wrap: the same reason as the root's line — many
                voters add lines, never width. --%>
                <div class="mt-1.5 flex flex-wrap items-center gap-1.5">
                  <%!-- Answering this reply, rather than the thread: the
                  next reply names this message as its branch, so it
                  nests under it for every client reading the log. --%>
                  <button
                    type="button"
                    phx-click="reply-to"
                    phx-value-key={reply["key"]}
                    aria-pressed={if @reply_key == reply["key"], do: "true", else: "false"}
                    aria-label="Reply to this message"
                    title="Reply to this message"
                    class={[
                      "inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1.5 text-xs leading-none transition-colors",
                      if(@reply_key == reply["key"],
                        do: "border-accent bg-active font-medium text-paper",
                        else: "border-edge bg-raised text-dim hover:border-accent hover:text-accent"
                      )
                    ]}
                  >
                    Reply
                  </button>
                  <Heart.pill
                    key={reply["key"]}
                    liked={reply["key"] in @my_likes}
                    pending={MapSet.member?(@like_pending, reply["key"])}
                  />
                  <Likers.chips
                    ids={Map.get(@likes_by, reply["key"], [])}
                    profiles={@profiles}
                    rev={@blob_rev}
                  />
                </div>
              </div>
            </div>

            <p :if={@replies == []} class="mt-6 text-sm italic text-faint">
              No replies yet.
            </p>

            <form
              id="reply-form"
              phx-submit="reply"
              aria-busy={@reply_pending}
              phx-hook="Attach"
              data-attach-zone
              class="mt-6 border-t border-edge pt-4"
            >
              <label for="reply-body" class="sr-only">Reply</label>
              <div
                :if={@reply_to_name}
                id="reply-target"
                phx-hook="ReplyTarget"
                data-target={@reply_key}
                data-focus={to_string(@reply_focus)}
                class="mb-2 flex flex-wrap items-center gap-2 text-xs"
              >
                <span class="text-dim">
                  Replying to <span class="font-medium text-paper">{@reply_to_name}</span>
                </span>
                <button
                  type="button"
                  phx-click="reply-root"
                  class="rounded border border-edge px-2 py-0.5 text-dim transition hover:text-paper"
                >
                  Reply to the thread instead
                </button>
              </div>
              <div class="relative">
                <textarea
                  id="reply-body"
                  name="body"
                  phx-hook="Mentions"
                  data-draft-event="reply-draft"
                  phx-change="reply-draft"
                  phx-debounce="300"
                  readonly={@reply_pending}
                  placeholder="Write a reply…"
                  rows="3"
                  class="w-full resize-none rounded border border-edge bg-input px-3 py-2 text-sm text-paper placeholder:text-dim focus:border-focus focus:outline-none"
                >{@reply_body}</textarea>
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
              <p :if={@reply_error} role="alert" class="mt-1 text-xs text-bad">
                {@reply_error}
              </p>
              <%!-- A slow answer keeps its words in the box and says so,
              so the wait never reads as a lost reply. --%>
              <p
                :if={@reply_pending}
                id="reply-status"
                role="status"
                class="mt-1 flex items-center gap-1.5 text-xs text-info"
              >
                <span class="h-1.5 w-1.5 shrink-0 animate-pulse rounded-full bg-current"></span>
                Sending your reply. It stays in the box until it goes through.
              </p>
              <%!-- A wait that runs on says why it is long: the store is
              behind, and the reply is still on its way. --%>
              <p :if={@reply_slow} id="reply-slow" role="status" class="mt-1 text-xs text-dim">
                The store is slow just now. Your reply is still going out.
              </p>
              <p
                id="reply-attach-status"
                phx-update="ignore"
                data-attach-status
                role="status"
                class="mt-1 text-xs text-faint"
              >
              </p>
              <div class="mt-2 flex items-center justify-end gap-3">
                <span :if={@self_id} class="mr-auto min-w-0 truncate text-xs text-faint">
                  Replying as {Ident.display_name(@self_id, @profiles)}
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
                  phx-disable-with="Replying…"
                  disabled={@reply_pending}
                >
                  {if @reply_pending, do: "Replying…", else: "Reply"}
                </button>
              </div>
            </form>
          </div>
        </div>
      </section>
    </Shell.app>
    """
  end
end
