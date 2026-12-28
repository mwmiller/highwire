defmodule HighWireWeb.TimelineLiveTest do
  use HighWireWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  test "timeline renders", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")

    assert html =~ "Timeline"
    # sidecar disabled under test
    assert html =~ "Publishing is turned off"
    # the feed scroller carries the scroll-position hook, so returning
    # from a post lands where the reader left off
    assert html =~ ~s(id="feed-scroller" phx-hook="FeedScroll")
  end

  test "tab activity events toggle timeline polling", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")

    assert html =~ "Timeline"

    assert render_hook(view, "tab-inactive", %{}) =~ "Timeline"
    assert render_hook(view, "tab-active", %{}) =~ "Timeline"
  end

  test "about page still renders, with the shared left rail", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/about")
    assert html =~ "HighWire"
    assert html =~ ~s(title="Settings")
  end

  test "the timeline header leaves network status to the rail", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")

    [header] = Regex.run(~r/<header[^>]*>.*?<\/header>/s, html)

    # The rail's network mark is the one way in. The reading header no
    # longer carries a peer count that changes width under the tabs.
    refute header =~ ~s(href="/network")
    refute header =~ "Connections and dialing"
    refute header =~ "transfer-activity"
    refute header =~ "Recent network activity"
    assert html =~ ~s(id="rail-network")
  end

  test "the header shows the search index status", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")

    # engine disabled under test — same contract as the network chip:
    # the indicator renders its state rather than hiding. It is a dot
    # beside the search box, so the state rides on data-status (and the
    # tooltip), not on label text.
    assert html =~ ~s(id="search-index-status")
    assert html =~ ~s(data-status="disabled")
  end

  test "a crawling index says it is behind without reporting its progress", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      assigns = socket.assigns
      changed = Map.put(assigns.__changed__, :index_status, true)
      assigns = %{assigns | index_status: {:crawling, 60_000}, __changed__: changed}
      %{state | socket: %{socket | assigns: assigns}}
    end)

    # A message wakes the view so it renders the change (and the barrier
    # puts the diff in the test client's mailbox before it is asked).
    send(view.pid, :nudge)
    :sys.get_state(view.pid)
    html = render(view)

    # The reader is told results may be incomplete, not how many messages
    # the crawler has behind it.
    assert html =~ "Search is still warming up, so results may be incomplete"
    refute html =~ "messages so far"
  end

  test "a blocked feed's rows leave the timeline", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    hidden = "@blockedfeed=.ed25519"
    kept = "@keptfeed=.ed25519"

    msgs = [
      post_msg("%hidden.sha256", hidden, "words from the blocked feed"),
      post_msg("%kept.sha256", kept, "words from the kept feed")
    ]

    html = notify(view, feed_payload(msgs, self_id: "@me=.ed25519"))
    assert html =~ "words from the blocked feed"
    assert html =~ "words from the kept feed"

    # The block lands: the feed's activity is no longer the reader's to
    # read, so its rows leave the tab while everyone else's stay.
    html =
      notify(view, feed_payload(msgs, self_id: "@me=.ed25519") |> Map.put(:blocked, [hidden]))

    refute html =~ "words from the blocked feed"
    assert html =~ "words from the kept feed"
  end

  test "the contacts rail never sits empty", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")
    assert html =~ "No contacts yet"
  end

  test "the contacts rail offers a shuffle once contacts exist", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")
    refute html =~ ~s(phx-click="shuffle-contacts")

    payload = %{
      feed_payload([])
      | self_id: "@me=.ed25519",
        follows: ["@me=.ed25519", "@alice=.ed25519"],
        contacts: ["@alice=.ed25519"]
    }

    html = notify(view, payload)
    assert html =~ ~s(phx-click="shuffle-contacts")
  end

  test "the rail shows Whom to follow when a payload carries suggestions", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")
    # the section keeps its heading when there is nothing to offer yet
    assert html =~ "Whom to follow"
    assert html =~ "Friend-of-friend suggestions will appear here"

    row = %{"id" => "@stranger=.ed25519", "followers" => 2}
    html = notify(view, %{feed_payload([]) | suggestions: [row]})

    assert html =~ "Whom to follow"
    refute html =~ "No suggestions yet"
    # followers ride on hover; the row itself carries no numbers
    assert html =~ "a few followers"
    # With no profile loaded the name falls back to the shortened id,
    # and the row still links to the full one.
    assert html =~ ~s(href="/profile?id=%40stranger%3D.ed25519")
  end

  test "the rail offers another set", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")

    # Present whether or not a set is loaded yet — an empty rail can
    # still ask for one.
    assert html =~ "Shuffle"

    # The ranking runs off-process, so there is no round trip for the
    # press to wait in: it is answered by taking the hold, and the
    # button stays down until an answer lands.
    html = element(view, ~s(button[phx-click="refresh-suggestions"])) |> render_click()
    assert html =~ "Finding…"
    assert html =~ ~r/phx-click="refresh-suggestions"[^>]*disabled/

    # A second press in the meantime has the same ranking to do again,
    # so the handler holds the door shut as well as the button does.
    html = render_click(view, "refresh-suggestions", %{})
    assert html =~ "Finding…"

    # The answer comes back over the next payload: the set is on the
    # rail and the button is available again.
    row = %{"id" => "@stranger=.ed25519", "followers" => 2}
    html = notify(view, %{feed_payload([]) | suggestions: [row]})

    assert html =~ "Shuffle"
    refute html =~ "Finding…"
    assert html =~ "a few followers"
  end

  test "a set that never comes back lets go of the button", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    html = element(view, ~s(button[phx-click="refresh-suggestions"])) |> render_click()
    assert html =~ "Finding…"

    # The ranking went quiet: the hold ends of its own accord, so the
    # rail is never left with a button that cannot be pressed.
    send(view.pid, :suggestions_hold_over)
    _ = render_click(view, "expand", %{"key" => "__notify__"})

    html = render(view)
    assert html =~ "Shuffle"
    refute html =~ "Finding…"
  end

  test "the contacts rail caps the list and offers to expand it", %{conn: conn} do
    follows = for i <- 1..20, do: "@contact#{i}:.ed25519"
    # the draw HighWire.Contacts would hold for this list: seven of the twenty
    contacts = Enum.take(follows, 7)

    {:ok, view, _html} = live(conn, "/")
    html = notify(view, feed_payload([], follows: follows, contacts: contacts))

    # The collapsed rail shows the draw; the rest wait behind the toggle.
    assert html =~ ~r/>\s*All\s*</
    assert count_visible_contacts(html, follows) == 7

    html = render_click(view, "toggle-contacts", %{})
    assert html =~ "contact20"
    assert html =~ ~r/>\s*Fewer\s*</
    assert count_visible_contacts(html, follows) == 20

    html = render_click(view, "toggle-contacts", %{})
    assert html =~ ~r/>\s*All\s*</
    assert count_visible_contacts(html, follows) == 7
  end

  test "the collapsed rail holds its draw across payloads", %{conn: conn} do
    follows = for i <- 1..20, do: "@contact#{i}:.ed25519"
    contacts = Enum.take(follows, 7)

    {:ok, view, _html} = live(conn, "/")
    html = notify(view, feed_payload([], follows: follows, contacts: contacts))
    window = visible_contacts(html, follows)
    assert length(window) == 7

    # Payloads arrive on every broadcast; the draw is unchanged, so the
    # rail must not reshuffle out from under the reader.
    same = notify(view, feed_payload([], follows: follows, contacts: contacts))
    assert visible_contacts(same, follows) == window
  end

  test "the rail follows a redrawn contact list", %{conn: conn} do
    follows = for i <- 1..20, do: "@contact#{i}:.ed25519"

    {:ok, view, _html} = live(conn, "/")
    html = notify(view, feed_payload([], follows: follows, contacts: Enum.take(follows, 7)))
    assert visible_contacts(html, follows) == Enum.take(follows, 7)

    # The follow list changed, so HighWire.Contacts drew a fresh handful.
    redrawn = Enum.take(Enum.drop(follows, 7), 7)
    html = notify(view, feed_payload([], follows: follows, contacts: redrawn))
    assert visible_contacts(html, follows) == redrawn
  end

  test "reply snippets render markdown as its text, not its source" do
    msg = %{
      "value" => %{"content" => %{"text" => "**loud** take\n> quoted [link](http://x.test)"}}
    }

    preview = HighWireWeb.TimelineLive.snippet(msg, %{rev: 0})

    refute preview =~ "**"
    refute preview =~ "]("
    assert preview =~ "loud take"
    assert preview =~ "quoted link"
  end

  test "composer renders on the Public tab and tracks drafts", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")

    assert html =~ ~s(id="compose")
    assert html =~ "Write a post…"
    assert html =~ "Publish"

    html = render_change(view, "compose-draft", %{"body" => "half a thought"})
    assert html =~ "half a thought"
  end

  test "the composer's avatar opens my profile", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    html = notify(view, feed_payload([], self_id: "@me=.ed25519"))

    assert html =~ ~s(href="/profile?id=%40me%3D.ed25519")
  end

  test "blank publish is rejected locally", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    html =
      view
      |> form("#compose", %{"body" => "   "})
      |> render_submit()

    assert html =~ "Nothing to publish."
  end

  test "publishing with the engine disabled reports it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    html =
      view
      |> form("#compose", %{"body" => "hello world"})
      |> render_submit()

    assert html =~ "Publishing is turned off in this configuration."
  end

  test "a publish is held down while the engine takes it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([], self_id: "@me=.ed25519"))
    render_change(view, "compose-draft", %{"body" => "hello world"})

    # The press is answered by the button taking the hold: the post is
    # on its way, and a second press in the meantime is a duplicate
    # rather than a second post.
    html = view |> form("#compose", %{"body" => "hello world"}) |> render_submit()

    assert html =~ ~r/disabled=""\s*>\s*Publishing…/
    assert html =~ ~s(id="compose-status")
    assert html =~ "Your post stays in the box until it goes through."
    # The box is held, not emptied: the words stay on screen for the wait.
    assert html =~ ~s(readonly="")

    # The engine is off under test, so the publish refuses: the box
    # keeps what was written, the reason is said, and the button is
    # back in reach for a retry.
    html = wait_for_publish_answer(view)
    assert html =~ "Not connected yet. Try again in a moment."
    assert html =~ "hello world"
    refute html =~ ~r/disabled=""\s*>\s*Publishing…/
  end

  describe "private composer" do
    # Stand up the Private tab with a follow to address, since the
    # engine is off under test and the sidebar would be empty.
    defp private_view(conn, contacts \\ ["@peer=.ed25519"]) do
      {:ok, view, _html} = live(conn, "/")
      render_click(view, "view", %{"v" => "private"})

      :sys.replace_state(view.pid, fn state ->
        socket = state.socket
        assigns = socket.assigns

        changed =
          assigns.__changed__
          |> Map.put(:all_contacts, assigns.all_contacts)
          |> Map.put(:self_id, assigns.self_id)
          |> Map.put(:status, assigns.status)

        assigns =
          assigns
          |> Map.put(:all_contacts, contacts)
          |> Map.put(:self_id, "@me=.ed25519")
          |> Map.put(:status, :ok)
          |> Map.put(:__changed__, changed)

        %{state | socket: %{socket | assigns: assigns}}
      end)

      send(view.pid, :nudge)
      :sys.get_state(view.pid)
      view
    end

    test "the composer appears on the Private tab with a recipient list", %{conn: conn} do
      view = private_view(conn)
      html = render(view)

      assert html =~ ~s(id="compose")
      assert html =~ "Private thread. Choose who can read it."
      assert html =~ ~s(name="recipients[]")
      assert html =~ ~s(value="@peer=.ed25519")
    end

    test "a private post without a recipient is refused locally", %{conn: conn} do
      view = private_view(conn)

      html =
        view
        |> form("#compose", %{"body" => "just me"})
        |> render_submit()

      assert html =~ "Choose at least one recipient."
    end

    test "a private post to more people than a box carries is refused locally", %{conn: conn} do
      chosen = for i <- 1..8, do: "@peer#{i}=.ed25519"
      view = private_view(conn, chosen)

      html =
        view
        |> form("#compose", %{"body" => "a crowd", "recipients" => chosen})
        |> render_submit()

      assert html =~ "A private message reaches 7 people; this one has 9. Nothing was sent."
      assert html =~ "Choose who can read it."
    end

    test "a recipient selection survives a draft keystroke", %{conn: conn} do
      view = private_view(conn)

      html =
        render_change(view, "compose-draft", %{
          "body" => "half",
          "recipients" => ["@peer=.ed25519"]
        })

      assert html =~ "half"
      assert html =~ ~s(value="@peer=.ed25519" checked)
    end

    test "the composer is hidden on the Public tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      assert render(view) =~ ~s(id="compose")
      refute render(view) =~ "Private thread. Choose who can read it."
    end
  end

  describe "event rows from the engine window" do
    test "follow events land on the Public tab in chronological context", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%root-old.sha256", "@bob=.ed25519", now - 60_000, %{
          "type" => "post",
          "text" => "oldest words"
        }),
        ssb_msg("%follow-dave.sha256", "@alice:.ed25519", now - 2_000, %{
          "type" => "contact",
          "contact" => "@dave=.ed25519"
        }),
        ssb_msg("%root-new.sha256", "@carol=.ed25519", now - 500, %{
          "type" => "post",
          "text" => "newest words"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))
      dave = URI.encode_www_form("@dave=.ed25519")

      assert html =~ "followed"
      assert pos(html, "newest words") < pos(html, dave)
      assert pos(html, dave) < pos(html, "oldest words")
    end

    test "events stay on Public — other tabs keep the thread-only scope", %{conn: conn} do
      now = 1_700_000_000_000
      me = "@me:.ed25519"

      msgs = [
        ssb_msg("%root-mine.sha256", me, now - 5_000, %{
          "type" => "post",
          "text" => "my own words"
        }),
        ssb_msg("%follow-dave.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "contact",
          "contact" => "@dave=.ed25519"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs, self_id: me))
      dave = URI.encode_www_form("@dave=.ed25519")

      assert html =~ "my own words"
      assert html =~ dave

      html = render_click(view, "view", %{"v" => "participating"})
      assert html =~ "my own words"
      refute html =~ dave
    end

    test "search does not crash on the Private tab", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%root-secret.sha256", "@alice:.ed25519", now, %{
          "type" => "post",
          "text" => "secret words"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      _html = notify(view, feed_payload(msgs, self_id: "@me:.ed25519"))

      _html = render_click(view, "view", %{"v" => "private"})

      # search_rows filters the window through in_scope?, which had no
      # :private clause — any query on this tab raised a
      # FunctionClauseError and took the view down with it.
      html = render_click(view, "search", %{"q" => "secret"})
      assert is_binary(html)
    end

    test "a long list of follows says how many more in words", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for i <- 1..35 do
          ssb_msg("%follow-#{i}.sha256", "@alice:.ed25519", now + i * 60_000, %{
            "type" => "contact",
            "contact" => "@person#{i}=.ed25519",
            "following" => true
          })
        end

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # Three chips, then the rest as words: the button carries the sentence
      # on, so no noun and no "of".
      assert html =~ "and dozens more"
      refute html =~ "of more"
    end

    test "blocks land as their own rows beside follows and unfollows", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%follow-dave.sha256", "@alice:.ed25519", now - 2_000, %{
          "type" => "contact",
          "contact" => "@dave=.ed25519",
          "following" => true
        }),
        ssb_msg("%block-eve.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "contact",
          "contact" => "@eve=.ed25519",
          "blocking" => true
        }),
        ssb_msg("%unfollow-frank.sha256", "@alice:.ed25519", now - 500, %{
          "type" => "contact",
          "contact" => "@frank=.ed25519",
          "following" => false
        }),
        ssb_msg("%unblock-hank.sha256", "@alice:.ed25519", now - 250, %{
          "type" => "contact",
          "contact" => "@hank=.ed25519",
          "blocking" => false
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # each direction is named, not lumped under "followed"
      assert html =~ "followed"
      assert html =~ "blocked"
      assert html =~ "unfollowed"
      assert html =~ "unblocked"

      dave = URI.encode_www_form("@dave=.ed25519")
      eve = URI.encode_www_form("@eve=.ed25519")
      frank = URI.encode_www_form("@frank=.ed25519")
      hank = URI.encode_www_form("@hank=.ed25519")

      assert html =~ dave
      assert html =~ eve
      assert html =~ frank
      assert html =~ hank

      # one row per direction, newest activity first
      assert pos(html, hank) < pos(html, frank)
      assert pos(html, frank) < pos(html, eve)
      assert pos(html, eve) < pos(html, dave)
    end

    test "a reply seated under a follow change names the change", %{conn: conn} do
      now = 1_700_000_000_000

      # A contact edit's own row is grouped with the other contact edits,
      # but a reply to it can head a thread row of its own: the payload
      # merges each collapsed row's anchor message into the window, and a
      # reply that threaded under that key hangs its row on the anchor.
      # The row draws that message, which carries no text — so it has to
      # carry the direction too, or the row names no change at all.
      unfollow =
        ssb_msg("%unfollow-maya.sha256", "@peter:.ed25519", now, %{
          "type" => "contact",
          "contact" => "@maya=.ed25519",
          "following" => false
        })

      answer =
        ssb_msg("%answer.sha256", "@alice:.ed25519", now + 1_000, %{
          "type" => "post",
          "text" => "that seems harsh",
          "root" => "%unfollow-maya.sha256",
          "branch" => "%unfollow-maya.sha256"
        })

      payload = feed_payload([unfollow, answer], self_id: "@me:.ed25519")

      contact =
        Enum.find(
          payload.feed,
          &(&1.kind == :contact and &1.msg["key"] == unfollow["key"])
        )

      # The anchor is the row's own message, not the raw edit: the
      # collapse keeps the direction, and the message it stands for
      # states it.
      assert contact.msg["value"]["content"]["following"] == false

      row = %{contact | kind: :thread, root_key: unfollow["key"], replies: 1, recent: [answer]}

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, %{payload | feed: [row]})

      assert html =~ ~s(data-key="%unfollow-maya.sha256")
      assert html =~ "unfollowed"
      assert html =~ "that seems harsh"
    end

    test "a reply the roots view previews is not drawn again beside it", %{conn: conn} do
      now = 1_700_000_000_000

      # One conversation, arriving two ways: the roots view heads a thread
      # at the unfollow and previews the answer, while the window feed
      # leaves that answer standing alone — nothing hangs a conversation
      # from a contact. Both name the same message, so the tab draws one
      # row rather than the answer twice.
      unfollow =
        ssb_msg("%unfollow-maya.sha256", "@peter:.ed25519", now, %{
          "type" => "contact",
          "contact" => "@maya=.ed25519",
          "following" => false
        })

      answer =
        ssb_msg("%answer.sha256", "@alice:.ed25519", now + 1_000, %{
          "type" => "post",
          "text" => "that seems harsh",
          "root" => "%unfollow-maya.sha256",
          "branch" => "%unfollow-maya.sha256"
        })

      payload = feed_payload([unfollow, answer], self_id: "@me:.ed25519")

      contact =
        Enum.find(
          payload.feed,
          &(&1.kind == :contact and &1.msg["key"] == unfollow["key"])
        )

      head = %{
        contact
        | kind: :thread,
          root_key: unfollow["key"],
          rooted?: true,
          replies: 1,
          recent: [answer]
      }

      # The window's own answer: the contact row and the reply standing
      # alone beside it, which is how this conversation reached the tab.
      window = HighWire.Timeline.build_feed([unfollow, answer], "@me:.ed25519", %{})

      {:ok, view, _html} = live(conn, "/")
      _html = notify(view, %{payload | feed: [head | window]})
      feed = view |> element("#feed-column") |> render()

      # One row: the unfollow, how many answered it, and the answer's words.
      assert length(Regex.scan(~r/id="row-/, feed)) == 1
      assert feed =~ "unfollowed"
      assert feed =~ "single reply"
      assert feed =~ "that seems harsh"
    end

    test "a reply folded into a follow change still shows in Participating", %{conn: conn} do
      now = 1_700_000_000_000
      me = "@me:.ed25519"

      # The window leaves my answer under Peter's unfollow standing alone,
      # and the collapse folds it onto the contact row. That row is a
      # contact row now, so the tab that keeps what the reader is part of
      # has to keep it too — the answer is theirs, and dropping the row
      # with the contact would drop their own words from the tab.
      unfollow =
        ssb_msg("%unfollow-maya.sha256", "@peter:.ed25519", now, %{
          "type" => "contact",
          "contact" => "@maya=.ed25519",
          "following" => false
        })

      answer =
        ssb_msg("%answer.sha256", me, now + 1_000, %{
          "type" => "post",
          "text" => "that seems harsh",
          "root" => "%unfollow-maya.sha256",
          "branch" => "%unfollow-maya.sha256"
        })

      payload = feed_payload([unfollow, answer], self_id: me)

      contact =
        Enum.find(
          payload.feed,
          &(&1.kind == :contact and &1.msg["key"] == unfollow["key"])
        )

      # The roots view heads a thread at the unfollow and previews the
      # answer, without knowing who wrote it.
      head = %{
        contact
        | kind: :thread,
          root_key: unfollow["key"],
          rooted?: true,
          replies: 1,
          recent: [answer]
      }

      window = HighWire.Timeline.build_feed([unfollow, answer], me, %{})

      {:ok, view, _html} = live(conn, "/")
      _ = notify(view, %{payload | feed: [head | window]})

      html = render_click(view, "view", %{"v" => "participating"})
      assert html =~ "unfollowed"
      assert html =~ "single reply"
      assert html =~ "that seems harsh"
    end

    test "a reply folded into a follow change still shows in Mentions", %{conn: conn} do
      now = 1_700_000_000_000
      me = "@me:.ed25519"

      # Someone answered Peter's unfollow and named the reader in the same
      # breath. The reply rides on the contact row in Public, so the tab
      # that collects mentions has to find it there rather than lose the
      # row with the contact it is drawn on.
      unfollow =
        ssb_msg("%unfollow-maya.sha256", "@peter:.ed25519", now, %{
          "type" => "contact",
          "contact" => "@maya=.ed25519",
          "following" => false
        })

      answer =
        ssb_msg("%answer.sha256", "@peter:.ed25519", now + 1_000, %{
          "type" => "post",
          "text" => "you too " <> me,
          "root" => "%unfollow-maya.sha256",
          "branch" => "%unfollow-maya.sha256"
        })

      payload = feed_payload([unfollow, answer], self_id: me)

      contact =
        Enum.find(
          payload.feed,
          &(&1.kind == :contact and &1.msg["key"] == unfollow["key"])
        )

      head = %{
        contact
        | kind: :thread,
          root_key: unfollow["key"],
          rooted?: true,
          replies: 1,
          recent: [answer]
      }

      window = HighWire.Timeline.build_feed([unfollow, answer], me, %{})

      {:ok, view, _html} = live(conn, "/")
      _ = notify(view, %{payload | feed: [head | window]})

      html = render_click(view, "view", %{"v" => "mentions"})
      assert html =~ "unfollowed"
      assert html =~ "single reply"
      assert html =~ "you too"
    end

    test "a cooled-off spate keeps its own line beside the live one", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%block-old.sha256", "@alice:.ed25519", now - :timer.hours(48), %{
          "type" => "contact",
          "contact" => "@eve=.ed25519",
          "blocking" => true
        }),
        ssb_msg("%block-new.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "contact",
          "contact" => "@frank=.ed25519",
          "blocking" => true
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      eve = URI.encode_www_form("@eve=.ed25519")
      frank = URI.encode_www_form("@frank=.ed25519")

      # two lines, not one row re-counting the older spate — the live
      # spate is anchored at the newest edit and the cooled-off one keeps
      # its own anchor, so the row dedupe must not collapse them. Counted
      # inside the feed: the rail's marks legend names blocks too.
      feed = view |> element("#feed-column") |> render()
      assert count(feed, "blocked") == 2
      assert html =~ eve
      assert html =~ frank
      assert pos(html, frank) < pos(html, eve)
    end

    test "a newer follow replaces the loaded follow row for that author", %{conn: conn} do
      now = 1_700_000_000_000

      first = [
        ssb_msg("%follow-bob.sha256", "@alice:.ed25519", now - 5_000, %{
          "type" => "contact",
          "contact" => "@bob=.ed25519"
        })
      ]

      second = [
        ssb_msg("%follow-carol.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "contact",
          "contact" => "@carol=.ed25519"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      bob = URI.encode_www_form("@bob=.ed25519")
      carol = URI.encode_www_form("@carol=.ed25519")

      html = notify(view, feed_payload(first))
      assert html =~ bob
      assert count(html, "followed") == 1

      html = notify(view, feed_payload(second))
      refute html =~ bob
      assert html =~ carol
      assert count(html, "followed") == 1
    end

    test "posts show who liked them instead of a count", %{conn: conn} do
      now = 1_700_000_000_000
      liker = "@dana:.ed25519"

      msgs = [
        ssb_msg("%root-liked.sha256", "@alice:.ed25519", now - 5_000, %{
          "type" => "post",
          "text" => "the thing"
        }),
        ssb_msg("%vote-dana.sha256", liker, now - 1_000, %{
          "type" => "vote",
          "vote" => %{"link" => "%root-liked.sha256", "value" => 1, "expression" => "like"}
        })
      ]

      payload =
        feed_payload(msgs)
        |> Map.put(:profiles, %{liker => %{name: "Dana", image: nil}})

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, payload)

      # the liker is named on their avatar...
      assert html =~ "Dana"
      # ...and the like control is one obvious pill with a pressed state.
      assert html =~ ~s(phx-click="like")
      assert html =~ "aria-pressed="
    end

    test "every liker links to their profile, with none folded into a +N", %{conn: conn} do
      now = 1_700_000_000_000
      likers = for i <- 1..6, do: "@liker#{i}=.ed25519"

      votes =
        likers
        |> Enum.with_index(1)
        |> Enum.map(fn {id, i} ->
          ssb_msg("%vote-#{i}.sha256", id, now - i * 1_000, %{
            "type" => "vote",
            "vote" => %{"link" => "%root-six.sha256", "value" => 1, "expression" => "like"}
          })
        end)

      msgs =
        [
          ssb_msg("%root-six.sha256", "@alice:.ed25519", now - 9_000, %{
            "type" => "post",
            "text" => "the thing"
          })
        ] ++ votes

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # Six voters, six faces, six ways to their profile: the list is
      # the count, so the fifth and sixth are not cut off behind a "+N".
      for id <- likers do
        assert html =~ ~s(href="/profile?id=#{URI.encode_www_form(id)}")
      end

      refute html =~ ~s(text-faint">+2</span>)
    end

    test "a row's face opens that person's profile, like every other face", %{conn: conn} do
      now = 1_700_000_000_000
      alice = "@alice:.ed25519"

      msgs = [
        ssb_msg("%face-row.sha256", alice, now - 1_000, %{
          "type" => "post",
          "text" => "hello"
        })
      ]

      payload =
        feed_payload(msgs)
        |> Map.put(:profiles, %{alice => %{name: "Alice", image: nil}})

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, payload)

      href = ~s(href="/profile?id=#{URI.encode_www_form(alice)}")

      # The tile and the byline are two ways to the same page — and the
      # tile carries the name itself, so it says who it is on its own.
      assert html =~ ~s(aria-label="Alice")
      assert count(html, href) == 2
    end

    test "a refused like on the feed falls back to the last payload", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%root-unliked.sha256", "@alice:.ed25519", now - 5_000, %{
          "type" => "post",
          "text" => "the thing"
        })
      ]

      payload = feed_payload(msgs, self_id: "@me=.ed25519")

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, payload)
      assert html =~ ~s(aria-label="Like")

      # The press fills the heart at once and holds the pill down: the
      # reader's own like is shown before the engine has answered, and a
      # second press in the meantime is a duplicate.
      held = element(view, ~s(button[aria-label="Like"])) |> render_click()

      assert held =~ ~s(aria-pressed="true")
      assert held =~ ~r/phx-click="like"[^>]*disabled/

      # The engine is off under test, so the publish refuses: the
      # optimistic fill must not linger on a row the store never saw,
      # and the reader is told what happened rather than left to notice
      # the heart empty again.
      html = wait_for_like_answer(view)
      refute html =~ ~s(aria-pressed="true")
      assert html =~ "That like didn&#39;t go through"
    end

    test "an engine refusal on a like names what stopped it", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%root-paused.sha256", "@alice=.ed25519", now - 5_000, %{
          "type" => "post",
          "text" => "the thing"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      _html = notify(view, feed_payload(msgs, self_id: "@me=.ed25519"))

      # The store holds the feed behind the network, so it refuses the vote.
      send(
        view.pid,
        {:like_done, "%root-paused.sha256",
         {:error,
          %{
            "name" => "Error",
            "message" =>
              "this node holds your feed to sequence 3 but it reaches 5 elsewhere; " <>
                "publishing is paused until it has caught up"
          }}}
      )

      html = render(view)

      assert html =~ "the store has not caught up with your feed"
      refute html =~ "That like didn&#39;t go through. Try again."
    end

    test "an engine refusal on a post names what stopped it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")

      # The store caps the message size, so it refuses the post.
      send(
        view.pid,
        {:publish_done, false,
         {:error,
          %{
            "name" => "Error",
            "message" => "encoded message must not be larger than ~8 KB (this one is ~9 KB)"
          }}}
      )

      html = render(view)

      assert html =~ "This post is too long for the store"
      refute html =~ "must not be larger"

      # The store holds the feed behind the network, so it refuses the post.
      send(
        view.pid,
        {:publish_done, false,
         {:error,
          "this node holds your feed to sequence 3 but it reaches 5 elsewhere; " <>
            "publishing is paused until it has caught up"}}
      )

      html = render(view)

      assert html =~ "The store has not caught up with your feed"
      refute html =~ "publishing is paused"
    end

    test "a publish the task cannot finish still answers", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")

      # A task that raises reports the crash, so the box comes back up and
      # points at the timeline instead of staying held.
      send(view.pid, {:publish_done, false, {:error, {:crashed, :boom}}})
      html = render(view)

      assert html =~ "Look at the timeline before you post it again"
      refute :sys.get_state(view.pid).socket.assigns.compose_pending
    end

    test "channel subscriptions say which channel and which way, folded by direction",
         %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%sub-core.sha256", "@alice:.ed25519", now - 6_000, %{
          "type" => "channel",
          "channel" => "core",
          "subscribed" => true
        }),
        ssb_msg("%sub-ssb.sha256", "@alice:.ed25519", now - 5_000, %{
          "type" => "channel",
          "channel" => "#ssb-show",
          "subscribed" => true
        }),
        ssb_msg("%sub-emacs.sha256", "@alice:.ed25519", now - 4_000, %{
          "type" => "channel",
          "channel" => "#emacs",
          "subscribed" => true
        }),
        ssb_msg("%unsub-rant.sha256", "@alice:.ed25519", now - 3_000, %{
          "type" => "channel",
          "channel" => "#rant",
          "subscribed" => false
        }),
        ssb_msg("%sub-nochannel.sha256", "@alice:.ed25519", now - 2_000, %{
          "type" => "channel",
          "subscribed" => true
        }),
        ssb_msg("%toggle.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "channel"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # subscriptions made in one sitting are one row, newest first like a
      # contact spate, and a leading # is neither doubled nor dropped
      assert html =~ "subscribed to #emacs, #ssb-show, #core"
      refute html =~ "subscribed to #ssb-show"

      # the other direction keeps a row of its own
      assert html =~ "unsubscribed from #rant"
      refute html =~ "sent a channel message"

      # a toggle that names no channel still reads as a toggle
      assert html =~ "toggled a channel subscription"
    end

    test "about updates name the profile they touch", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%about-alice.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "about",
          "about" => "@alice:.ed25519",
          "name" => "Alice"
        }),
        ssb_msg("%about-bob.sha256", "@alice:.ed25519", now - 500, %{
          "type" => "about",
          "about" => "@bob=.ed25519",
          "description" => "Bob's bio"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # No profiles are loaded in this payload, so the target resolves to
      # its short id — the label still names the profile it touched,
      # which is the point. Alice's update is about Alice herself, and a
      # row already names its author, so it reads as her own profile
      # rather than repeating her name.
      bob = HighWire.Avatar.short_id("@bob=.ed25519")

      assert html =~ "set their display name"
      refute html =~ "set #{HighWire.Avatar.short_id("@alice:.ed25519")}"
      assert html =~ "wrote #{bob}"
      assert html =~ "bio"
      refute html =~ "sent a about"

      # The author's name is the row's only affordance and links to their
      # profile. Both messages here are authored by @alice; the about
      # *subject* (@bob) is named in the sentence but is not the link.
      assert html =~ ~s(href="/profile?id=#{URI.encode_www_form("@alice:.ed25519")}")
      refute html =~ ~s(href="/profile?id=#{URI.encode_www_form("@bob=.ed25519")}")
    end

    test "a post body clamps to four lines and carries an expand toggle", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%long-post.sha256", "@alice:.ed25519", now, %{
          "type" => "post",
          "text" => "a long post body"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # The body renders clamped and the toggle ships hidden: whether a
      # body actually overflows depends on width and markdown, so the
      # ClampRows hook measures and reveals it — the server never decides.
      assert html =~ "line-clamp-4"
      assert html =~ "data-clamp-toggle"
      assert html =~ ~s(phx-value-key="%long-post.sha256")
      assert html =~ "Show more"

      html = render_click(view, "expand", %{"key" => "%long-post.sha256"})

      # Expanded: the clamp is gone and the toggle now offers to collapse.
      refute html =~ "line-clamp-4"
      assert html =~ ~s(data-expanded="true")
      assert html =~ "Show fewer"
    end

    test "pub, room alias and post-edit rows read as sentences, not protocol types", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%pub-freesocial.sha256", "@alice:.ed25519", now - 3_000, %{
          "type" => "pub",
          "address" => %{"host" => "pub.freesocial.co", "port" => 8008}
        }),
        ssb_msg("%alias-linuxuser.sha256", "@alice:.ed25519", now - 2_000, %{
          "type" => "room/alias",
          "alias" => "linuxuser",
          "room" => "@room=.ed25519"
        }),
        ssb_msg("%edit-root.sha256", "@alice:.ed25519", now - 1_500, %{
          "type" => "post",
          "text" => "the original post"
        }),
        ssb_msg("%edit-rev.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%edit-root.sha256",
          "text" => "the revised post"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      assert html =~ "announced the pub pub.freesocial.co"
      assert html =~ "registered the alias linuxuser"

      # The post-edit revises a post in the window, so it collapses onto
      # that post's row: the row carries the newest text rather than a
      # bare "edited their post" line pointing nowhere.
      assert html =~ "the revised post"
      refute html =~ "the original post"

      refute html =~ "sent a pub message"
      refute html =~ "sent a room/alias message"
      refute html =~ "sent a post-edit message"
    end

    test "an unknown protocol type still reads as a phrase, not a slug", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%weird.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "secret-thing"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      assert html =~ "sent a secret thing message"
    end

    test "a run of unknown messages reads as one row, not an expandable stack", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for {key, type, ago} <- [
              {"%mc1.sha256", "movieclub/new", 3_000},
              {"%mc2.sha256", "movieclub/review", 2_000},
              {"%mc3.sha256", "movieclub/new", 1_000}
            ] do
          ssb_msg(key, "@alice:.ed25519", now - ago, %{
            "type" => type,
            "title" => "film"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # One line for the burst, anchored on the newest message: the
      # family was repeated, and the sub-type is nothing to a reader who
      # does not implement the protocol.
      assert count(html, "sent some movieclub messages") == 1
      refute html =~ "movieclub new"
      refute html =~ "movieclub review"
      refute html =~ "+2 more"
      refute html =~ "Show fewer"
    end

    test "rendered rows ask Timeline to profile authors no payload carried", %{conn: conn} do
      now = 1_700_000_000_000
      author = "@pagedauthor=.ed25519"

      msgs = [
        ssb_msg("%root-paged.sha256", author, now - 1_000, %{
          "type" => "post",
          "text" => "from an older page"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      # The payload carries no profiles map entry for the author.
      notify(view, feed_payload(msgs))

      # The request lands on the supervised Timeline as a parked want —
      # the same path cursor-page rows use once the engine is up.
      wants = :sys.get_state(HighWire.Timeline).profile_wants
      assert MapSet.member?(wants, author)
    end

    test "the rail asks Timeline to profile suggestion rows no payload carried", %{conn: conn} do
      id = "@railsuggest=.ed25519"

      {:ok, view, _html} = live(conn, "/")
      # What a freshly drawn set looks like: the rows arrive, and the
      # profiles map — built from window participants and follows —
      # carries nothing for them.
      notify(view, feed_payload([], suggestions: [%{"id" => id, "followers" => 7}]))

      # Asked for on render, not on the next finalize: the feed id of a
      # suggestion is neither followed nor in the window, so without
      # this it would wait out the heartbeat on its identicon.
      wants = :sys.get_state(HighWire.Timeline).profile_wants
      assert MapSet.member?(wants, id)
    end

    test "an edited post is marked edited", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%ed-root.sha256", "@alice:.ed25519", now - 2_000, %{
          "type" => "post",
          "text" => "first draft"
        }),
        ssb_msg("%ed-rev.sha256", "@alice:.ed25519", now - 1_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%ed-root.sha256",
          "text" => "final draft"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      # The row shows the revision's text and admits it was revised.
      assert html =~ "final draft"
      refute html =~ "first draft"
      assert html =~ "edited"
      refute html =~ "edited by"
    end

    test "a post revised by several feeds names them", %{conn: conn} do
      now = 1_700_000_000_000

      msgs = [
        ssb_msg("%multi-root.sha256", "@alice:.ed25519", now - 3_000, %{
          "type" => "post",
          "text" => "v1"
        }),
        ssb_msg("%multi-e1.sha256", "@alice:.ed25519", now - 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%multi-root.sha256",
          "text" => "v2"
        }),
        ssb_msg("%multi-e2.sha256", "@bob=.ed25519", now - 1_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%multi-root.sha256",
          "text" => "v3"
        })
      ]

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      alice = HighWire.Avatar.short_id("@alice:.ed25519")
      bob = HighWire.Avatar.short_id("@bob=.ed25519")

      assert html =~ "v3"
      assert html =~ "edited by #{bob}, #{alice}"
    end
  end

  describe "composer mentions" do
    test "the popup suggests follows and profiles, and closes cleanly", %{conn: conn} do
      alice = "@vkdMlsuBgzzo5eLS3LZLdqnBpZ26OauJOMIq9gQ2E7E=.ed25519"

      {:ok, view, html} = live(conn, "/")
      assert html =~ "phx-hook=\"Mentions\""

      payload =
        feed_payload([])
        |> Map.put(:follows, [alice])
        |> Map.put(:profiles, %{alice => %{name: "Alice Smith", image: nil}})

      notify(view, payload)

      # a typed prefix matches on display name...
      html = render_click(view, "mention-query", %{"q" => "ali"})
      assert html =~ "id=\"mention-list\""
      assert html =~ "Alice Smith"
      assert html =~ "data-id=\"" <> alice <> "\""

      # ...a bare sigil lists everyone known...
      html = render_click(view, "mention-query", %{"q" => ""})
      assert html =~ "Alice Smith"

      # ...an id fragment matches too (typing a short id)...
      html = render_click(view, "mention-query", %{"q" => "vkdmlsu"})
      assert html =~ "Alice Smith"

      # ...and no match retires the popup rather than rendering an
      # empty box.
      html = render_click(view, "mention-query", %{"q" => "zzzz"})
      refute html =~ "id=\"mention-list\""

      html = render_click(view, "mention-close", %{})
      refute html =~ "id=\"mention-list\""
    end
  end

  test "a replication wave lights the new rows, once", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    now = System.system_time(:millisecond)
    alice = ssb_msg("%a.alice", "@alice.ed25519", now, %{"type" => "post", "text" => "first"})
    bob = ssb_msg("%b.bob", "@bob.ed25519", now + 1, %{"type" => "post", "text" => "second"})

    # Empty store — the first real payload is all arrival.
    assert notify(view, feed_payload([alice])) =~ "gossip-arrived"

    # The same wave again: nothing new, and the glow retires.
    refute notify(view, feed_payload([alice])) =~ "gossip-arrived"

    # Replication brings a newer post: only that wave lights up.
    assert notify(view, feed_payload([bob, alice])) =~ "gossip-arrived"
  end

  test "post rows expose a focusable open-post link", %{conn: conn} do
    alice = "@alice:.ed25519"
    now = 1_700_000_000_000
    msg = ssb_msg("%keyboard-open.sha256", alice, now, %{"type" => "post", "text" => "open me"})

    {:ok, view, _html} = live(conn, "/")

    html =
      notify(
        view,
        feed_payload([msg]) |> Map.put(:profiles, %{alice => %{name: "Alice", image: nil}})
      )

    assert html =~ ~s(role="link")
    assert html =~ ~s(tabindex="0")
    assert html =~ ~s(aria-label="Open post by Alice")

    render_hook(view, "open-post", %{"key" => msg["key"]})
    assert_redirect(view, "/post/" <> Base.url_encode64(msg["key"], padding: false))
  end

  test "rows are named after their message, not their position", %{conn: conn} do
    now = 1_700_000_000_000
    token = fn key -> Base.url_encode64(key, padding: false) end

    older =
      ssb_msg("%older-a.sha256", "@alice.ed25519", now - 50_000, %{
        "type" => "post",
        "text" => "older words"
      })

    newer =
      ssb_msg("%newer-b.sha256", "@bob.ed25519", now - 1_000, %{
        "type" => "post",
        "text" => "newer words"
      })

    {:ok, view, _html} = live(conn, "/")
    html = notify(view, feed_payload([older, newer]))

    id_a = "row-" <> token.("%older-a.sha256")
    id_b = "row-" <> token.("%newer-b.sha256")

    assert html =~ ~s(id="#{id_a}")
    assert html =~ ~s(id="#{id_b}")
    # the article inside the row carries the same token, not the index
    assert html =~ ~s(id="post-#{token.("%older-a.sha256")}")
    assert pos(html, id_b) < pos(html, id_a)

    # A newer post lands on top. Both rows shift down a place — the
    # position changes, the identity is the message, so the id must not.
    newest =
      ssb_msg("%newest-c.sha256", "@carol.ed25519", now, %{
        "type" => "post",
        "text" => "brand new words"
      })

    html = notify(view, feed_payload([newest, older, newer]))

    assert html =~ ~s(id="#{id_a}")
    assert html =~ ~s(id="#{id_b}")
    assert pos(html, "row-" <> token.("%newest-c.sha256")) < pos(html, id_b)
    assert pos(html, id_b) < pos(html, id_a)
  end

  test "the rail network mark counts gossip connections", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")
    refute html =~ "3 live"

    send(view.pid, {HighWire.Timeline, :gossip, %{connected: 3}})

    assert render(view) =~ "3 live"
  end

  test "network activity never enters the header", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    send(view.pid, {HighWire.Timeline, :transfer, %{active?: true}})

    refute render(view) =~ "transfer-activity"
    refute render(view) =~ "Recent network activity"
  end

  test "search reaches replies, not just rendered roots", %{conn: conn} do
    now = System.system_time(:millisecond)

    root =
      ssb_msg("%root-x.sha256", "@alice.ed25519", now - 1_000, %{
        "type" => "post",
        "text" => "the main topic"
      })

    reply =
      ssb_msg("%reply-x.sha256", "@bob.ed25519", now, %{
        "type" => "post",
        "text" => "obscure side point",
        "root" => "%root-x.sha256"
      })

    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([root, reply]))

    # The reply's text appears in no rendered root — only the window's
    # flat message list carries it — yet searching it surfaces the row.
    html = render_change(view, "search", %{"q" => "obscure"})
    assert html =~ "the main topic"

    html = render_change(view, "search", %{"q" => "main topic"})
    assert html =~ "the main topic"

    html = render_change(view, "search", %{"q" => "zzznope"})

    # The query is still out. Nothing is known yet, so the view says so
    # rather than presenting "no matches" as an answer.
    assert html =~ "Searching…"
    refute html =~ "Nothing matches"

    html = wait_for_search_answer(view)
    assert html =~ "Nothing matches"
    refute html =~ "the main topic"
  end

  test "the author field narrows the rows on screen", %{conn: conn} do
    now = System.system_time(:millisecond)

    alice =
      ssb_msg("%alice-author.sha256", "@alice.ed25519", now - 1_000, %{
        "type" => "post",
        "text" => "garden plans"
      })

    bob =
      ssb_msg("%bob-author.sha256", "@bob.ed25519", now, %{
        "type" => "post",
        "text" => "garden tools"
      })

    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([alice, bob]))

    # The rows on screen answer the field too, not just the index: the
    # window filter reads the same query the index does.
    _html = render_change(view, "search", %{"q" => "author:@alice"})
    html = wait_for_search_answer(view)

    assert html =~ "garden plans"
    refute html =~ "garden tools"
  end

  test "the author field finds a person by display name", %{conn: conn} do
    now = System.system_time(:millisecond)
    alice = "@alice.ed25519"

    post =
      ssb_msg("%named-author.sha256", alice, now, %{
        "type" => "post",
        "text" => "a garden note"
      })

    {:ok, view, _html} = live(conn, "/")

    notify(
      view,
      feed_payload([post]) |> Map.put(:profiles, %{alice => %{name: "Alice Liddell", image: nil}})
    )

    _html = render_change(view, "search", %{"q" => "author:liddell"})
    html = wait_for_search_answer(view)

    assert html =~ "a garden note"

    _html = render_change(view, "search", %{"q" => "author:carroll"})
    html = wait_for_search_answer(view)

    refute html =~ "a garden note"
  end

  test "the channel field narrows the rows on screen", %{conn: conn} do
    now = System.system_time(:millisecond)

    filed =
      ssb_msg("%filed-channel.sha256", "@alice.ed25519", now - 1_000, %{
        "type" => "post",
        "text" => "tour dates",
        "channel" => "/music"
      })

    other =
      ssb_msg("%other-channel.sha256", "@bob.ed25519", now, %{
        "type" => "post",
        "text" => "tour photos",
        "channel" => "/photos"
      })

    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([filed, other]))

    _html = render_change(view, "search", %{"q" => "channel:#music tour"})
    html = wait_for_search_answer(view)

    assert html =~ "tour dates"
    refute html =~ "tour photos"
  end

  test "search results leave out a blocked feed and a row already on screen", %{conn: conn} do
    now = System.system_time(:millisecond)

    shown =
      ssb_msg("%shown-hit.sha256", "@alice.ed25519", now, %{
        "type" => "post",
        "text" => "needle in the open"
      })

    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([shown], blocked: ["@mallory.ed25519"]))

    _html = render_change(view, "search", %{"q" => "needle"})
    _html = wait_for_search_answer(view)

    send(
      view.pid,
      {:search_results, "needle",
       [
         %{key: "%shown-hit.sha256", author: "@alice.ed25519", text: "needle in the open", ts: 2},
         %{
           key: "%blocked-hit.sha256",
           author: "@mallory.ed25519",
           text: "needle in the dark",
           ts: 1
         }
       ]}
    )

    html = render(view)

    # The one already on screen stays a row, not a second entry; the
    # blocked feed's post is not shown at all; and with nothing left the
    # results section is gone.
    refute html =~ ~s(id="search-results")
    refute html =~ "needle in the dark"
    assert count(html, "needle in the open") == 1
  end

  test "a query asked before comes back without asking the index again", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    _html = render_change(view, "search", %{"q" => "needle"})

    # The store's own answer is still on its way here. Wait it out first,
    # or a late empty fold would land after the planted hits below and
    # cache that emptiness in their place.
    wait_for_search_answer(view)

    send(
      view.pid,
      {:search_results, "needle",
       [%{key: "%cached-hit.sha256", author: "@alice.ed25519", text: "a cached match", ts: 1}]}
    )

    assert render(view) =~ "a cached match"

    _html = render_change(view, "search", %{"q" => ""})
    refute render(view) =~ "a cached match"

    # Back to a query this view already answered: the hits return at
    # once, with no "Searching…" and no second fold over the index.
    html = render_change(view, "search", %{"q" => "needle"})

    assert html =~ "a cached match"
    refute html =~ "Searching…"
  end

  test "an empty search shows how to narrow by author and channel", %{conn: conn} do
    now = System.system_time(:millisecond)

    post =
      ssb_msg("%hint-root.sha256", "@alice.ed25519", now, %{
        "type" => "post",
        "text" => "a garden note"
      })

    {:ok, view, html} = live(conn, "/")

    # The hint belongs to the moment a search comes up empty; a timeline
    # with no query is not the place for a lesson in syntax.
    refute html =~ "search-syntax-hint"

    notify(view, feed_payload([post]))

    render_change(view, "search", %{"q" => "zzznope"})
    html = wait_for_search_answer(view)

    assert html =~ "Nothing matches"
    assert html =~ ~s(id="search-syntax-hint")
    assert html =~ "to search one person"
  end

  test "the search box offers its filters before a search comes up empty", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")

    assert html =~ ~s(id="search-filters")
    assert html =~ "Narrow a search"
    assert html =~ "author:~name"
    assert html =~ "channel:#tag"
  end

  test "an empty result names what the query asked for", %{conn: conn} do
    now = System.system_time(:millisecond)

    post =
      ssb_msg("%label-root.sha256", "@alice.ed25519", now, %{
        "type" => "post",
        "text" => "a garden note"
      })

    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([post]))

    render_change(view, "search", %{"q" => "author:@nobody"})
    html = wait_for_search_answer(view)

    assert html =~ "Nothing matches any post by @nobody"
    refute html =~ "Nothing matches “author:@nobody”"
  end

  test "a full result list says it is the newest matches", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    _html = render_change(view, "search", %{"q" => "needle"})
    _html = wait_for_search_answer(view)

    hits =
      for i <- 1..HighWire.SearchIndex.max_hits() do
        %{
          key: "%hit-#{i}.sha256",
          author: "@alice.ed25519",
          text: "needle #{i}",
          ts: 1_700_000_000_000 + i
        }
      end

    send(view.pid, {:search_results, "needle", hits})
    assert render(view) =~ "The newest matches"
    refute render(view) =~ "200 matches"
  end

  test "search reaches a nested reply through its thread's row", %{conn: conn} do
    now = System.system_time(:millisecond)

    root =
      ssb_msg("%root-deep.sha256", "@alice.ed25519", now - 2_000, %{
        "type" => "post",
        "text" => "the thread head"
      })

    mid =
      ssb_msg("%mid-deep.sha256", "@bob.ed25519", now - 1_000, %{
        "type" => "post",
        "text" => "answered the head",
        "root" => "%root-deep.sha256"
      })

    fork =
      ssb_msg("%fork-deep.sha256", "@carol.ed25519", now, %{
        "type" => "post",
        "text" => "buried remark",
        "root" => "%mid-deep.sha256",
        "fork" => "%root-deep.sha256"
      })

    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([root, mid, fork]))

    # A nested reply's root names its parent, not the thread; keying the
    # row by that raw root matched no row at all. Normalized, the nested
    # reply's text surfaces the thread it belongs to.
    html = render_change(view, "search", %{"q" => "buried"})
    assert html =~ "the thread head"
  end

  test "search keeps a reply with the thread the feed drew it in", %{conn: conn} do
    now = System.system_time(:millisecond)

    head =
      ssb_msg("%head-gone.sha256", "@alice.ed25519", now - 3_000, %{
        "type" => "post",
        "text" => "a head the window still holds"
      })

    mid =
      ssb_msg("%mid-gone.sha256", "@bob.ed25519", now - 2_000, %{
        "type" => "post",
        "text" => "an answer in between",
        "root" => "%head-gone.sha256"
      })

    leaf =
      ssb_msg("%leaf-gone.sha256", "@carol.ed25519", now, %{
        "type" => "post",
        "text" => "a remark worth finding",
        "root" => "%mid-gone.sha256"
      })

    # The row is drawn from the head and carries the leaf as a preview, so
    # the row filter alone never sees the leaf's words. The window has let
    # the parent go, so only the head the fold resolved can place it — and
    # that head now rides on the message.
    feed = HighWire.Timeline.build_feed([head, mid, leaf], nil, %{})
    messages = [slim(leaf) |> Map.put("root_key", "%head-gone.sha256")]

    {:ok, view, _html} = live(conn, "/")
    _ = notify(view, %{feed_payload([head, mid, leaf]) | feed: feed, messages: messages})

    html = render_change(view, "search", %{"q" => "worth finding"})
    assert html =~ "a head the window still holds"
    assert html =~ "a remark worth finding"
  end

  test "a query in the URL reseeds the search on a fresh mount", %{conn: conn} do
    {:ok, view, html} = live(conn, "/?q=needle")

    # Opening the URL directly is the same state the browser restores after
    # a post unmounts the timeline. The box and the index query both come
    # back, rather than the reader landing on an unfiltered feed.
    assert html =~ ~s(value="needle")
    assert kicked_query(view) == "needle"
  end

  test "a search keeps its query in the URL without adding a history step", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    render_change(view, "search", %{"q" => "needle"})

    assert_patch(view, "/?q=needle")
  end

  test "a feed tab in the URL reseeds the selected tab", %{conn: conn} do
    {:ok, view, html} = live(conn, "/?view=mentions")

    assert :sys.get_state(view.pid).socket.assigns.view == :mentions
    assert html =~ ~r/<button[^>]*aria-current="true"[^>]*>\s*Mentions\s*<\/button>/
  end

  test "a search keeps the selected tab in the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/?view=mentions")

    render_change(view, "search", %{"q" => "needle"})

    assert_patch(view, "/?view=mentions&q=needle")
  end

  test "switching tabs leaves search and records the tab", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    render_change(view, "search", %{"q" => "needle"})
    assert_patch(view, "/?q=needle")

    html = render_click(view, "view", %{"v" => "mentions"})
    assert_push_event(view, "clear-search", %{})
    assert_patch(view, "/?view=mentions")

    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.view == :mentions
    assert assigns.q == ""
    refute html =~ ~s(id="search-results")
  end

  test "no tab looks selected while search spans every tab", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")

    assert html =~ ~r/<button[^>]*aria-current="true"[^>]*>\s*Public\s*<\/button>/

    html = render_change(view, "search", %{"q" => "needle"})

    refute html =~ ~s(aria-current="true")
  end

  test "a search says it is searching until the index answers", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([]))

    html = render_change(view, "search", %{"q" => "zzznope"})
    assert html =~ "Searching…"
    refute html =~ "Nothing matches"

    # The test store answers empty, and only then is that claim honest.
    html = wait_for_search_answer(view)
    refute html =~ "Searching…"
    assert html =~ "Nothing matches"
  end

  test "hits from an earlier query stay up while a new one is asked", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([]))
    render_change(view, "search", %{"q" => "needle"})
    wait_for_search_answer(view)

    send(
      view.pid,
      {:search_results, "needle",
       [%{key: "%h.sha256", author: "@alice.ed25519", text: "a needle", ts: 1_700_000_000_000}]}
    )

    assert render(view) =~ "a match"

    # While the new query is out, its predecessor's hits stay on screen
    # — still the best answer the view has — under the searching line.
    html = render_change(view, "search", %{"q" => "haystack"})
    assert html =~ ~s(id="search-results")
    assert html =~ "a match"
    assert html =~ "Searching…"

    # The new query's answer replaces them, so stale hits never outlive
    # the query that superseded them.
    send(view.pid, {:search_results, "haystack", []})
    html = render(view)
    refute html =~ ~s(id="search-results")
    assert html =~ "Nothing matches"
  end

  test "one query runs at a time — a typed-over query waits for the answer", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([]))

    # Stand in the state a kicked query leaves behind: one query out,
    # nothing answered. No real query has been asked in this test, so
    # only the messages sent below can answer anything.
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      assigns = socket.assigns

      changed =
        Map.merge(assigns.__changed__, %{q: true, search_q_kicked: true, search_state: true})

      assigns = %{
        assigns
        | q: "two",
          search_q_kicked: "one",
          search_state: :pending,
          __changed__: changed
      }

      %{state | socket: %{socket | assigns: assigns}}
    end)

    # Typed while the first query is out: registered, but not asked —
    # the kick belongs to the answer still in flight.
    render_change(view, "search", %{"q" => "three"})
    assert kicked_query(view) == "one"

    # The answer to the first query is stale for what is on screen, and
    # asks for that instead — once.
    send(view.pid, {:search_results, "one", []})
    assert kicked_query(view) == "three"

    # A straggling answer for the old query asks nothing a second time.
    send(view.pid, {:search_results, "one", []})
    assert kicked_query(view) == "three"

    # And the answer for what is on screen lands it.
    send(view.pid, {:search_results, "three", []})
    html = render(view)
    refute html =~ "Searching…"
    assert html =~ "Nothing matches"
  end

  test "a search the index cannot answer does not claim there are no matches", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    notify(view, feed_payload([]))

    # Wait the real answer out first, so nothing else is in flight and
    # the state below stands still.
    render_change(view, "search", %{"q" => "needle"})
    assert wait_for_search_answer(view) =~ "Nothing matches"

    # The state a query that could not be started leaves behind, which is
    # the one case where no answer is coming at all.
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      assigns = socket.assigns
      changed = Map.put(assigns.__changed__, :search_state, true)
      assigns = %{assigns | search_state: :stalled, __changed__: changed}
      %{state | socket: %{socket | assigns: assigns}}
    end)

    # A message wakes the view so it renders the change (and the barrier
    # puts the diff in the test client's mailbox before it is asked).
    send(view.pid, :nudge)
    :sys.get_state(view.pid)
    html = render(view)
    assert html =~ "Some results may be missing"
    refute html =~ "Nothing matches"
  end

  test "store hits are the results — no separate framing, no contradiction", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    render_change(view, "search", %{"q" => "needle"})

    # Wait the index's own (empty) answer out first; stand in the hits
    # after it, or a late fold would land on top of them.
    wait_for_search_answer(view)

    send(
      view.pid,
      {:search_results, "needle",
       [
         %{
           key: "%needle-hit.sha256",
           author: "@alice.ed25519",
           text: "a needle in the haystack",
           ts: 1_700_000_000_000
         }
       ]}
    )

    html = render(view)

    assert html =~ ~s(id="search-results")
    assert html =~ "a match"
    assert html =~ "in the haystack"
    # and nothing contradicts it or treats it as a side-channel
    refute html =~ "Nothing matches"
    refute html =~ "whole store"
  end

  test "a search hit's face and name lead to that person's profile", %{conn: conn} do
    alice = "@alice:.ed25519"

    {:ok, view, _html} = live(conn, "/")

    notify(
      view,
      feed_payload([]) |> Map.put(:profiles, %{alice => %{name: "Alice", image: nil}})
    )

    render_change(view, "search", %{"q" => "needle"})
    wait_for_search_answer(view)

    send(
      view.pid,
      {:search_results, "needle",
       [
         %{
           key: "%needle-hit.sha256",
           author: alice,
           text: "a needle in the haystack",
           ts: 1_700_000_000_000
         }
       ]}
    )

    html = render(view)
    href = ~s(href="/profile?id=#{URI.encode_www_form(alice)}")
    hit_id = "hit-" <> Base.url_encode64("%needle-hit.sha256", padding: false)

    # The hit still opens its post — through the row's hook now, whose
    # click handler steps aside for links, where a phx-click on the row
    # would have raced the profile link for the same click. The face
    # and the name go to the person.
    assert html =~ ~s(phx-hook="OpenPost")
    assert html =~ ~s(id="#{hit_id}")
    assert html =~ ~s(aria-label="Alice")
    assert html =~ ~s(role="link")
    assert html =~ ~s(tabindex="0")
    assert html =~ ~s(aria-label="Open post by Alice")
    assert count(html, href) == 2
  end

  test "the composer steps aside while search results are up", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    assert render(view) =~ ~s(id="compose")

    html = render_change(view, "search", %{"q" => "ugly"})
    refute html =~ ~s(id="compose")

    html = render_change(view, "search", %{"q" => ""})
    assert html =~ ~s(id="compose")
  end

  test "store snippets are a three-line window centred on the query", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    render_change(view, "search", %{"q" => "needle"})
    wait_for_search_answer(view)

    # match deep in a long body, with distinctive runs on either side
    long =
      String.duplicate("X", 500) <>
        " needle appears deep in this body " <> String.duplicate("Y", 500)

    send(
      view.pid,
      {:search_results, "needle",
       [%{key: "%long-hit.sha256", author: "@alice.ed25519", text: long, ts: 1_700_000_000_000}]}
    )

    html = render(view)

    assert html =~ "needle appears deep in this body"
    # the passage continues either side of the window, with ellipses
    assert html =~ "…"
    # and the window is bounded: neither unbroken run appears at full length
    refute html =~ String.duplicate("X", 130)
    refute html =~ String.duplicate("Y", 130)
  end

  test "a filtered query centres the snippet on its words", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    render_change(view, "search", %{"q" => "author:@alice needle"})
    wait_for_search_answer(view)

    # The field names a feed, not text in the post: the window has to
    # centre on the word that is actually there.
    long =
      String.duplicate("X", 500) <>
        " needle appears deep in this body " <> String.duplicate("Y", 500)

    send(
      view.pid,
      {:search_results, "author:@alice needle",
       [%{key: "%field-hit.sha256", author: "@alice.ed25519", text: long, ts: 1_700_000_000_000}]}
    )

    html = render(view)

    assert html =~ "needle appears deep in this body"
    refute html =~ String.duplicate("X", 130)
    refute html =~ String.duplicate("Y", 130)
  end

  test "store snippets open and close on whole words", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    render_change(view, "search", %{"q" => "needle"})
    wait_for_search_answer(view)

    # the cut lands mid-word on both sides: 140 is inside "alpha", 340 is
    # inside "omega" — the snippet must still carry both words whole
    long = String.duplicate("alpha ", 40) <> "needle" <> String.duplicate(" omega", 40)

    send(
      view.pid,
      {:search_results, "needle",
       [%{key: "%word-hit.sha256", author: "@alice.ed25519", text: long, ts: 1_700_000_000_000}]}
    )

    html = render(view)

    assert html =~ "…alpha alpha"
    assert html =~ "omega…"
    refute html =~ "…lpha"
    refute html =~ "omeg…"
  end

  describe "feed coherence" do
    test "a conversation shows one row however its replies name their parent", %{conn: conn} do
      base = 1_700_000_000_000

      head =
        ssb_msg("%head-split.sha256", "@alice.ed25519", base - 10_000, %{
          "type" => "post",
          "text" => "the head of the conversation"
        })

      parent =
        ssb_msg("%parent-split.sha256", "@bob.ed25519", base - 5_000, %{
          "type" => "post",
          "text" => "a reply that names the head",
          "root" => "%head-split.sha256"
        })

      leaf =
        ssb_msg("%leaf-split.sha256", "@carol.ed25519", base, %{
          "type" => "post",
          "text" => "a reply naming an intermediate parent",
          "root" => "%parent-split.sha256"
        })

      payload = feed_payload([leaf, parent, head])

      # The feed hands one conversation back as two rows: the replies
      # grouped under the parent they name, and the head on its own. The
      # window still holds the chain between them.
      split =
        HighWire.Timeline.build_feed([head, parent], nil, %{}) ++
          HighWire.Timeline.build_feed([leaf], nil, %{})

      {:ok, view, _html} = live(conn, "/")
      _html = notify(view, %{payload | feed: split})
      feed = view |> element("#feed-column") |> render()

      # One row for the conversation, showing the message at its top and
      # the reply the other row knew.
      assert length(Regex.scan(~r/id="row-/, feed)) == 1
      assert feed =~ "the head of the conversation"
      assert feed =~ "a reply that names the head"
    end

    test "collapsed previews order by the bump, not by claim or arrival alone",
         %{conn: conn} do
      base = 1_700_000_000_000

      head =
        ssb_msg("%head-skew.sha256", "@alice.ed25519", base - 20_000, %{
          "type" => "post",
          "text" => "the conversation"
        })

      # Claims a time well past the one it was received at — a skewed
      # clock. Claimed, it is the newest in the thread; the feed's bump
      # (min of claimed and received) seats it oldest.
      skewed =
        ssb_msg("%skewed.sha256", "@bob.ed25519", base + 5_000, %{
          "type" => "post",
          "text" => "claimed a future time",
          "root" => "%head-skew.sha256"
        })
        |> Map.put("timestamp", base - 10_000)

      # The later arrival claims the earlier time: received last, the
      # bump puts it after the one that arrived first.
      later =
        ssb_msg("%later-skew.sha256", "@carol.ed25519", base - 3_000, %{
          "type" => "post",
          "text" => "claimed an older time",
          "root" => "%head-skew.sha256"
        })
        |> Map.put("timestamp", base - 1_000)

      first =
        ssb_msg("%first-skew.sha256", "@dave.ed25519", base - 2_000, %{
          "type" => "post",
          "text" => "claimed and arrived first",
          "root" => "%head-skew.sha256"
        })
        |> Map.put("timestamp", base - 2_000)

      roots = %{"%skewed.sha256" => "%head-skew.sha256"}

      # Two passes reach the tab with a row each: the head already previews
      # two replies, and the skewed one comes alone with its head resolved
      # from the graph. The collapse merges their previews, and they must
      # read in the order the rows are ordered — by the bump, oldest first
      # as the template reverses the newest-first store.
      split =
        HighWire.Timeline.build_feed([head, later, first], nil, %{}) ++
          HighWire.Timeline.build_feed([skewed], nil, %{}, roots)

      {:ok, view, _html} = live(conn, "/")
      _ = notify(view, %{feed_payload([head, later, first, skewed]) | feed: split})
      feed = view |> element("#feed-column") |> render()

      assert length(Regex.scan(~r/id="row-/, feed)) == 1

      # Oldest first, as the rows read: the future-dated claim is oldest by
      # its arrival, and the older claim out of the two arrived replies is
      # older by the time it claims.
      assert pos(feed, "claimed a future time") < pos(feed, "claimed an older time")
      assert pos(feed, "claimed an older time") < pos(feed, "claimed and arrived first")
    end

    test "a row keeps the head the feed resolved when the window cannot walk to it",
         %{conn: conn} do
      base = 1_700_000_000_000

      head =
        ssb_msg("%head-graph.sha256", "@alice.ed25519", base - 10_000, %{
          "type" => "post",
          "text" => "the head the graph kept"
        })

      leaf =
        ssb_msg("%leaf-graph.sha256", "@carol.ed25519", base, %{
          "type" => "post",
          "text" => "the newest reply",
          "root" => "%parent-graph.sha256"
        })

      roots = %{
        "%leaf-graph.sha256" => "%head-graph.sha256",
        "%parent-graph.sha256" => "%head-graph.sha256"
      }

      # Two passes reach the tab with a row each: the head from a page,
      # and the leaf from a window that no longer holds the parent it
      # answers. The leaf's head is already resolved, but walking the
      # window again lands on the absent parent and would split it off.
      feed =
        HighWire.Timeline.build_feed([leaf], nil, %{}, roots) ++
          HighWire.Timeline.build_feed([head], nil, %{})

      {:ok, view, _html} = live(conn, "/")
      _ = notify(view, %{feed_payload([leaf]) | feed: feed})
      feed = view |> element("#feed-column") |> render()

      assert length(Regex.scan(~r/id="row-/, feed)) == 1
      assert feed =~ "the head the graph kept"
      assert feed =~ "the newest reply"
    end

    test "the collapsed row keeps the reader's own part in the conversation", %{conn: conn} do
      base = 1_700_000_000_000
      me = "@reader.ed25519"

      head =
        ssb_msg("%head-mine.sha256", "@alice.ed25519", base - 10_000, %{
          "type" => "post",
          "text" => "someone else started this"
        })

      mine =
        ssb_msg("%mine-self.sha256", me, base, %{
          "type" => "post",
          "text" => "and I answered",
          "root" => "%head-mine.sha256"
        })

      payload = feed_payload([head, mine], self_id: me)

      # The head comes back as its own row and my reply as another, so only
      # the reply row knows the reader is in the conversation. The merge has
      # to keep that, or the one row drops out of Participating.
      split =
        HighWire.Timeline.build_feed([head], me, %{}) ++
          HighWire.Timeline.build_feed([mine], me, %{})

      {:ok, view, _html} = live(conn, "/")
      _ = notify(view, %{payload | feed: split})

      html = render_click(view, "view", %{"v" => "participating"})
      assert html =~ "someone else started this"
      assert html =~ "and I answered"
    end

    test "a reply bumps an already-shown thread to the top", %{conn: conn} do
      base = 1_700_000_000_000

      root_a =
        ssb_msg("%root-a.sha256", "@alice.ed25519", base - 5_000, %{
          "type" => "post",
          "text" => "thread A"
        })

      root_b =
        ssb_msg("%root-b.sha256", "@bob.ed25519", base - 1_000, %{
          "type" => "post",
          "text" => "thread B"
        })

      {:ok, view, _html} = live(conn, "/")

      html = notify(view, feed_payload([root_a, root_b]))
      assert pos(html, "thread B") < pos(html, "thread A")

      # A reply to the older thread lands in the window: it must overtake
      # B, not stay frozen at its original position.
      reply_a =
        ssb_msg("%reply-a.sha256", "@carol.ed25519", base, %{
          "type" => "post",
          "text" => "bumping reply",
          "root" => "%root-a.sha256"
        })

      html = notify(view, feed_payload([reply_a, root_a, root_b]))
      assert pos(html, "thread A") < pos(html, "thread B")
    end

    test "a reply aging out of the window never sinks a loaded thread", %{conn: conn} do
      base = 1_700_000_000_000

      root_a =
        ssb_msg("%root-a.sha256", "@alice.ed25519", base - 5_000, %{
          "type" => "post",
          "text" => "thread A"
        })

      reply_a =
        ssb_msg("%reply-a.sha256", "@carol.ed25519", base, %{
          "type" => "post",
          "text" => "hot reply",
          "root" => "%root-a.sha256"
        })

      root_b =
        ssb_msg("%root-b.sha256", "@bob.ed25519", base - 1_000, %{
          "type" => "post",
          "text" => "thread B"
        })

      {:ok, view, _html} = live(conn, "/")

      html = notify(view, feed_payload([reply_a, root_a, root_b]))
      assert pos(html, "thread A") < pos(html, "thread B")

      # The window slid: A's reply aged out, so the fresh row's activity
      # dropped back to the root's time. The already-earned position
      # stays — the merge is raise-only.
      html = notify(view, feed_payload([root_a, root_b]))
      assert pos(html, "thread A") < pos(html, "thread B")
    end

    test "a bumped thread keeps its reply previews after the bump", %{conn: conn} do
      base = 1_700_000_000_000

      root =
        ssb_msg("%root-a.sha256", "@alice.ed25519", base - 10_000, %{
          "type" => "post",
          "text" => "the thread"
        })

      reply =
        ssb_msg("%reply-a.sha256", "@bob.ed25519", base, %{
          "type" => "post",
          "text" => "the bumping reply",
          "root" => "%root-a.sha256"
        })

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload([reply, root]))
      assert html =~ "the bumping reply"

      # A later heartbeat without the reply in the slice must not lose
      # the preview the bump earned.
      html = notify(view, feed_payload([root]))
      assert html =~ "the bumping reply"
    end

    test "each reply preview opens the reply it previews", %{conn: conn} do
      base = 1_700_000_000_000

      root =
        ssb_msg("%root-a.sha256", "@alice.ed25519", base - 10_000, %{
          "type" => "post",
          "text" => "the thread"
        })

      one =
        ssb_msg("%reply-one.sha256", "@bob.ed25519", base - 5_000, %{
          "type" => "post",
          "text" => "the first answer",
          "root" => "%root-a.sha256"
        })

      two =
        ssb_msg("%reply-two.sha256", "@carol.ed25519", base, %{
          "type" => "post",
          "text" => "the second answer",
          "root" => "%root-a.sha256"
        })

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload([root, one, two]))

      one_path = "/post/" <> Base.url_encode64("%reply-one.sha256", padding: false)
      two_path = "/post/" <> Base.url_encode64("%reply-two.sha256", padding: false)
      head_path = "/post/" <> Base.url_encode64("%root-a.sha256", padding: false)

      # A preview is a reply in its own right, so it carries the path of
      # that reply: the reader clicks the answer they want to read, and
      # the post view opens on it.
      assert html =~ ~s(href="#{one_path}")
      assert html =~ ~s(href="#{two_path}")
      # and not the thread's head, which the row itself opens
      refute html =~ ~s(href="#{head_path}")
    end

    test "a nested reply preview says which reply it answers", %{conn: conn} do
      base = 1_700_000_000_000

      root =
        ssb_msg("%nested-root.sha256", "@alice.ed25519", base - 10_000, %{
          "type" => "post",
          "text" => "the thread"
        })

      first =
        ssb_msg("%nested-first.sha256", "@bob.ed25519", base - 5_000, %{
          "type" => "post",
          "text" => "the first answer",
          "root" => "%nested-root.sha256",
          "branch" => ["%nested-root.sha256"]
        })

      second =
        ssb_msg("%nested-second.sha256", "@carol.ed25519", base, %{
          "type" => "post",
          "text" => "the nested answer",
          "root" => "%nested-root.sha256",
          "branch" => ["%nested-first.sha256"]
        })

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload([root, first, second]))

      # The previews read as a conversation: the answer to a reply names
      # the person it answers, while a reply to the thread itself stays
      # bare — the thread's head is the row it sat under.
      marker = "↳ " <> HighWire.Avatar.short_id("@bob.ed25519") <> ":"
      assert html =~ marker
      assert html =~ "the nested answer"
      assert count(html, "↳") == 1
    end

    test "the window's rows are capped so first paint isn't a wall of rows", %{conn: conn} do
      now = 1_700_000_000_000

      # More standalone roots than the tab cap; `words 1` is oldest.
      msgs =
        for i <- 1..(HighWireWeb.TimelineLive.max_tab_rows() + 40) do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - (200 - i) * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))

      capped = HighWireWeb.TimelineLive.max_tab_rows()
      assert count(html, "id=\"post-") == capped

      # The newest (highest-activity) rows survive the cap...
      assert html =~ "words #{capped + 40}"
      assert html =~ "words #{capped + 39}"
      # ...and the oldest were dropped, not all rendered.
      refute html =~ "words 1#{~s(</p>)}"
    end

    test "rows paged in past the window survive the cap", %{conn: conn} do
      now = 1_700_000_000_000
      capped = HighWireWeb.TimelineLive.max_tab_rows()

      # A window with more roots than the tab cap: first paint paints
      # exactly `capped` of them, the newest.
      msgs =
        for i <- 1..(capped + 40) do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - (200 - i) * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload(msgs))
      assert count(html, "id=\"post-") == capped

      # The next cursor page is older than everything the window
      # carried, which is the whole point of scrolling for it.
      older =
        for i <- 1..5 do
          ssb_msg("%old-#{i}.sha256", "@carol=.ed25519", now - (1_000 + i) * 1_000, %{
            "type" => "post",
            "text" => "deeper #{i}"
          })
        end

      page = %{rows: HighWire.Timeline.build_feed(older, nil, %{}), resume: 42, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render(view)

      assert html =~ "deeper 1"
      assert count(html, "id=\"post-") == capped + 5

      # A later heartbeat (same window) must not re-trim what the reader
      # paged in — the cap has to be idempotent, or the feed slides back
      # up on every broadcast.
      html = notify(view, feed_payload(msgs))
      assert html =~ "deeper 1"
      assert count(html, "id=\"post-") == capped + 5

      # And a second page keeps going deeper, beyond anything the window
      # could reach.
      deeper =
        for i <- 1..5 do
          ssb_msg("%deeper-#{i}.sha256", "@carol=.ed25519", now - (2_000 + i) * 1_000, %{
            "type" => "post",
            "text" => "ancient #{i}"
          })
        end

      page = %{rows: HighWire.Timeline.build_feed(deeper, nil, %{}), resume: 84, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render(view)

      assert html =~ "ancient 5"
      assert count(html, "id=\"post-") == capped + 10
    end

    test "a page the engine failed to return does not end the feed", %{conn: conn} do
      now = 1_700_000_000_000
      capped = HighWireWeb.TimelineLive.max_tab_rows()

      msgs =
        for i <- 1..(capped + 5) do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - (200 - i) * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      notify(view, feed_payload(msgs))

      # One page arrives, then the request for the next never comes back.
      older =
        for i <- 1..3 do
          ssb_msg("%old-#{i}.sha256", "@carol=.ed25519", now - (1_000 + i) * 1_000, %{
            "type" => "post",
            "text" => "deeper #{i}"
          })
        end

      page = %{rows: HighWire.Timeline.build_feed(older, nil, %{}), resume: 42, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render(view)
      assert html =~ "deeper 1"
      assert html =~ "feed-sentinel"

      send(view.pid, {:page_failed, :public, 42})
      html = render(view)

      # A failed load is not an empty last page. The rows already paged in
      # survive, `more` still stands, the sentinel stays — and the failure
      # says so with a manual way past it — so the feed keeps its way into
      # the past instead of quietly declaring itself finished for good.
      assert html =~ "deeper 1"
      assert html =~ "feed-sentinel"
      assert html =~ "feed-page-error"
      assert html =~ "Older posts did not load."
      assert html =~ "feed-load-more"
      assert html =~ "Try again"
      refute html =~ "feed-end"
    end

    test "a first page that never comes back is recognized, not read as the end", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for i <- 1..3 do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - i * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      notify(view, feed_payload(msgs))

      # The engine never answers the fill: this was the packaged app's
      # report — window rows on screen, then a false "End of feed." while
      # history still stood unasked. Now it reads as the failure it is,
      # with the manual load beside it.
      send(view.pid, {:page_failed, :public, nil})
      html = render(view)
      assert html =~ "words 1"
      assert html =~ "feed-page-error"
      assert html =~ "Older posts did not load."
      assert html =~ "feed-load-more"
      refute html =~ "feed-end"

      # The backoff's own retry asks again: the shell never loaded, so
      # the ask must not be dropped as "nothing outstanding" — the
      # failure line stays either way, which is what a drop would erase.
      send(view.pid, {:retry_page, :public, nil})
      html = render(view)
      assert html =~ "feed-page-error"
      refute html =~ "feed-end"
    end

    test "the manual load stands whenever there is more to ask for", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for i <- 1..3 do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - i * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      notify(view, feed_payload(msgs))

      page = %{rows: HighWire.Timeline.build_feed(msgs, nil, %{}), resume: 42, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render(view)

      # A browser push that never reached the server leaves no failure
      # signal at all — so the manual way past is on screen regardless,
      # and a stale retry from the superseded first page cannot hang a
      # failure line under a feed that is paging fine.
      assert html =~ "feed-load-more"
      assert html =~ "Load more"
      refute html =~ "feed-page-error"

      html = render_click(view, "load-more", %{})
      assert html =~ "Loading more…"
      refute html =~ "feed-end"
    end

    test "a failed page retries on a capped exponential backoff" do
      delay = &HighWireWeb.TimelineLive.page_retry_delay/1

      assert delay.(0) == 1_000
      assert delay.(1) == 2_000
      assert delay.(2) == 4_000
      # The cap keeps a long outage from stretching the retries without
      # bound.
      assert delay.(10) == 30_000
      assert delay.(50) == 30_000
    end

    test "the manual load reads from its own state" do
      label = &HighWireWeb.TimelineLive.load_more_label/2

      # A press holds the control while its answer is on the way, a
      # failure asks again, and otherwise the load is just offered.
      assert label.(true, true) == "Loading…"
      assert label.(true, false) == "Loading…"
      assert label.(false, true) == "Try again"
      assert label.(false, false) == "Load more"
    end

    test "the fill behind the window does not flash the loading bar", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for i <- 1..8 do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - i * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")

      # An updated payload turns the feed on and kicks its own first page
      # with a nil resume. That fill is a background top-up behind rows
      # the window already painted, so it must not read as "loading more"
      # over a feed the reader is reading.
      notify(view, feed_payload(msgs))
      html = render(view)
      assert html =~ "words 1"
      refute html =~ "feed-loading"

      # A page past the first is the reader's own scroll into the past, and
      # that one does say so.
      page = %{rows: HighWire.Timeline.build_feed(msgs, nil, %{}), resume: 42, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render_click(view, "load-more", %{})
      assert html =~ "Loading more…"
    end

    test "a page in flight tells the reader it is loading more", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for i <- 1..8 do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - i * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      notify(view, feed_payload(msgs))

      # With nothing outstanding the tail is silent.
      page = %{rows: HighWire.Timeline.build_feed(msgs, nil, %{}), resume: 42, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render(view)
      assert html =~ "feed-sentinel"
      refute html =~ "feed-loading"

      # Ask for the next page: the request is in flight, and says so.
      html = render_click(view, "load-more", %{})
      assert html =~ "feed-loading"
      assert html =~ "Loading more…"

      # It clears when the answer lands.
      send(view.pid, {:page_loaded, :public, 42, %{rows: [], resume: nil, more: false}})
      html = render(view)
      refute html =~ "feed-loading"
    end

    test "the feed says when it has run out, and stays quiet while searching", %{conn: conn} do
      now = 1_700_000_000_000

      msgs =
        for i <- 1..8 do
          ssb_msg("%root-#{i}.sha256", "@bob=.ed25519", now - i * 1_000, %{
            "type" => "post",
            "text" => "words #{i}"
          })
        end

      {:ok, view, _html} = live(conn, "/")
      notify(view, feed_payload(msgs))

      # More history below the fold: a sentinel, and no claim of an end.
      page = %{rows: HighWire.Timeline.build_feed(msgs, nil, %{}), resume: 42, more: true}
      send(view.pid, {:page_loaded, :public, nil, page})
      html = render(view)
      assert html =~ "feed-sentinel"
      refute html =~ "feed-end"

      # The next page reports nothing further back — that is the end.
      send(view.pid, {:page_loaded, :public, 42, %{rows: [], resume: nil, more: false}})
      html = render(view)
      refute html =~ "feed-sentinel"
      assert html =~ "End of feed."

      # A search is over matches, not over depth: the footer must not
      # read as "no more results" underneath the matches.
      html = render_click(view, "search", %{"q" => "words"})
      assert html =~ "words 1"
      refute html =~ "feed-end"
    end

    test "an empty feed does not claim to have reached the end", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      html = notify(view, feed_payload([]))

      refute html =~ "feed-end"
      assert html =~ "No messages yet."
    end
  end

  defp ssb_msg(key, author, ts, content) do
    %{"key" => key, "value" => %{"author" => author, "timestamp" => ts, "content" => content}}
  end

  # A like runs in its own task, so its answer lands a tick after the
  # press. Wait the pill out of its held state rather than sleeping a
  # fixed span.
  defp wait_for_like_answer(view, tries \\ 100) do
    if tries > 0 and MapSet.size(:sys.get_state(view.pid).socket.assigns.like_pending) > 0 do
      Process.sleep(10)
      wait_for_like_answer(view, tries - 1)
    else
      render(view)
    end
  end

  # A publish runs in its own task so the view keeps rendering while the
  # engine takes it. Wait the composer out of its publishing state rather
  # than sleeping a fixed span.
  defp wait_for_publish_answer(view, tries \\ 100) do
    html = render(view)

    if tries > 0 and html =~ ~s(id="compose-status") do
      Process.sleep(10)
      wait_for_publish_answer(view, tries - 1)
    else
      html
    end
  end

  # A store query runs in its own task, so the answer lands a tick after
  # the change that asked for it. Wait the view out of its searching
  # state rather than sleeping a fixed span, and read that state off the
  # socket so the wait is only over once the answer has been handled —
  # a render can lag it. The budget is generous because the suite runs
  # concurrently.
  defp wait_for_search_answer(view, tries \\ 500) do
    if tries > 0 and :sys.get_state(view.pid).socket.assigns.search_state == :pending do
      Process.sleep(10)
      wait_for_search_answer(view, tries - 1)
    else
      render(view)
    end
  end

  # The query last handed to the index — the coalescing invariant reads
  # straight off it: while an answer is out, the marker does not move.
  defp kicked_query(view) do
    :sys.get_state(view.pid).socket.assigns.search_q_kicked
  end

  # Mirrors the payload's search projection: only key, author, the stamp
  # and the post text's type/root survive the wire — plus the few extra
  # fields each event type's sentence is built from. Search reads nothing
  # else.
  defp slim(msg) do
    c = msg["value"]["content"]
    base = ["type", "text", "root", "fork"]

    fields =
      case c do
        %{"type" => type} when is_binary(type) ->
          Map.get(HighWire.Timeline.event_projection_fields(), type, [])

        _ ->
          []
      end

    %{
      "key" => msg["key"],
      "value" => %{
        "author" => msg["value"]["author"],
        "timestamp" => msg["value"]["timestamp"],
        "content" => Map.take(c, base ++ fields)
      }
    }
  end

  # A Timeline payload as finalize/1 broadcasts it — the window rows come
  # straight from the same builder the engine uses.
  # A public post in the shape the window hands the rows: the block filter
  # reads the author off `value.author`, the way the renderer does.
  defp post_msg(key, author, text) do
    %{
      "key" => key,
      "value" => %{
        "author" => author,
        "timestamp" => 1_700_000_000,
        "content" => %{"type" => "post", "text" => text}
      }
    }
  end

  defp feed_payload(msgs, opts \\ []) do
    self_id = Keyword.get(opts, :self_id)
    follows = Keyword.get(opts, :follows, [])
    suggestions = Keyword.get(opts, :suggestions, [])
    contacts = Keyword.get(opts, :contacts, [])
    blocked = Keyword.get(opts, :blocked, [])
    likes = HighWire.Timeline.likes_state(msgs)
    counts = HighWire.Timeline.like_counts(likes)

    # Every post the fold files carries its thread head, and search reads
    # that rather than walking the window, so the stand-in payload does too.
    roots = HighWire.Timeline.fold_thread_roots(msgs, %{})

    messages =
      Enum.map(msgs, fn msg ->
        case Map.get(roots, msg["key"]) do
          root when is_binary(root) -> Map.put(slim(msg), "root_key", root)
          _ -> slim(msg)
        end
      end)

    %{
      feed: HighWire.Timeline.build_feed(msgs, self_id, counts),
      messages: messages,
      like_counts: counts,
      likes_by: HighWire.Timeline.like_authors(likes),
      my_likes: HighWire.Timeline.my_likes(likes, self_id),
      index: Map.new(msgs, fn m -> {m["key"], m["value"]["author"]} end),
      follows: follows,
      self_id: self_id,
      profiles: %{},
      suggestions: suggestions,
      contacts: contacts,
      blocked: blocked
    }
  end

  defp notify(view, payload) do
    send(view.pid, {HighWire.Timeline, :updated, payload})
    # The send is async, so render/1 would return the pre-payload rows.
    # "expand" with a no-op key is a synchronous no-op that still forces
    # LiveView to drain the mailbox (and process the payload) first.
    _ = render_click(view, "expand", %{"key" => "__notify__"})
    render(view)
  end

  defp pos(html, needle) do
    case :binary.match(html, needle) do
      {idx, _} -> idx
      :nomatch -> flunk("expected #{inspect(needle)} in the feed HTML")
    end
  end

  defp count(html, needle) do
    html
    |> String.split(needle)
    |> length()
    |> Kernel.-(1)
  end

  # How many of the known follow ids actually appear in the rendered
  # HTML. The rail links each visible contact to its profile, and these
  # test ids are unique strings that appear nowhere else, so a simple
  # containment check counts the visible rows without depending on which
  # random handful the rail picked.
  # The rail renders each contact by its short id (Ident.short_id/1), so
  # containment has to look for that, not the full feed id.
  defp count_visible_contacts(html, follows) do
    Enum.count(follows, fn id -> String.contains?(html, HighWire.Avatar.short_id(id)) end)
  end

  # Which of the known follow ids appear, in the given order — enough to
  # tell whether the collapsed window held or moved between renders.
  defp visible_contacts(html, follows) do
    Enum.filter(follows, &String.contains?(html, HighWire.Avatar.short_id(&1)))
  end
end
