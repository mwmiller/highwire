defmodule HighWireWeb.PostLiveTest do
  use HighWireWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias HighWireWeb.Components.Heart
  alias HighWireWeb.PostLive

  @alice "@vkdMlsuBgzzo5eLS3LZLdqnBpZ26OauJOMIq9gQ2E7E=.ed25519"

  describe "a thread that does not load" do
    test "unknown key renders the not-found message", %{conn: conn} do
      key = Base.url_encode64("%missing=.sha256", padding: false)
      {:ok, _view, html} = live(conn, "/post/" <> key)

      # the copy is escaped in the markup, as all text is
      assert html =~ "That message hasn&#39;t arrived yet."
      # the rail still carries its section, with an explanation instead
      # of an empty column
      assert html =~ "In this thread"
      assert html =~ "Nothing loaded"
      # and a way back: the top bar's timeline icon, which Escape follows
      assert html =~ ~s(id="rail-timeline")
      refute html =~ ~s(id="post-back")
    end

    test "a transient fetch failure does not blank the thread on screen", %{conn: conn} do
      key = Base.url_encode64("%transient=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%transient=.sha256",
        "value" => %{
          "author" => @alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "seedkeep"}
        }
      }

      # Stand up the state a loaded thread has: a root on screen.
      seed_thread(view, root, [])
      assert render(view) =~ "seedkeep"

      # A broadcast re-reads the thread. With the engine off Timeline.post/1
      # answers nil — the same nil a timed-out fetch gives — and that must
      # not tell the reader the post is gone.
      send(view.pid, {HighWire.Timeline, :updated, %{}})
      :sys.get_state(view.pid)

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.root == root
      refute assigns.not_found
      assert render(view) =~ "seedkeep"

      # An unfinished read asks again on its own: a broadcast is not
      # promised to follow, and the reader's own answer must not wait on
      # one. The retry reloads the same thread, keeps it, and waits longer
      # for the next, rather than blanking the page.
      before = assigns.thread_retry_ms
      send(view.pid, :retry_thread)
      retried = :sys.get_state(view.pid).socket.assigns
      assert retried.root == root
      assert is_reference(retried.thread_retry)
      assert retried.thread_retry_ms > before
      assert render(view) =~ "seedkeep"
    end
  end

  describe "a thread read that did not finish" do
    test "is drawn once nothing this page sent is missing" do
      drawn = msg(@alice, "%keep-drawn=.sha256", "already here")

      post = %{
        root: msg(@alice, "%keep-drawn-root=.sha256", "the post"),
        replies: [drawn],
        focus: nil,
        complete: false
      }

      # The engine cut its view short, and this page waits on nothing it
      # sent: the read is drawn as it comes, and no timer asks again.
      assert PostLive.thread(post, %{root: post.root, replies: [drawn]}) ==
               {post.root, [drawn], false, false}
    end

    test "that names another root keeps the thread on screen" do
      root = msg(@alice, "%other-root=.sha256", "the post")
      drawn = msg(@alice, "%other-root-drawn=.sha256", "already here")

      # A root walk the engine cut short can come back round a reply. The
      # read names another root, so it is not drawn over the thread the
      # reader opened, and the page asks again.
      post = %{
        root: msg(@alice, "%other-root-walked=.sha256", "a reply, not the root"),
        replies: [drawn],
        focus: nil,
        complete: false
      }

      assert PostLive.thread(post, %{root: root, replies: [drawn]}) ==
               {root, [drawn], false, true}

      # Even with no reply drawn yet, the root on screen stands: the read
      # is not drawn over the page the reader opened.
      assert PostLive.thread(post, %{root: root, replies: []}) == {root, [], false, true}
    end

    test "that names another root is drawn when the page has none yet" do
      post = %{
        root: msg(@alice, "%other-empty-root=.sha256", "the post"),
        replies: [],
        focus: nil,
        complete: false
      }

      assert PostLive.thread(post, %{root: nil, replies: []}) ==
               {post.root, [], false, false}
    end

    test "draws the replies it did answer when the page has none yet" do
      partial = msg(@alice, "%nothing-drawn-partial=.sha256", "cut short")

      post = %{
        root: msg(@alice, "%nothing-drawn-root=.sha256", "the post"),
        replies: [partial],
        focus: nil,
        complete: false
      }

      # A thread mounted before its read finished has nothing to keep, so
      # it draws what the read answered.
      assert PostLive.thread(post, %{root: post.root, replies: []}) ==
               {post.root, [partial], false, false}
    end

    test "a finished read replaces the thread and stops asking" do
      drawn = msg(@alice, "%finished-drawn=.sha256", "already here")
      read = msg(@alice, "%finished-read=.sha256", "the answer")

      post = %{
        root: msg(@alice, "%finished-root=.sha256", "the post"),
        replies: [read],
        focus: nil,
        complete: true
      }

      assert PostLive.thread(post, %{root: post.root, replies: [drawn]}) ==
               {post.root, [read], false, false}
    end
  end

  describe "a reply this page published" do
    test "stays on the page through a complete read that does not carry it yet" do
      root = msg(@alice, "%sent-root=.sha256", "the post")
      sent = msg(@alice, "%sent-reply=.sha256", "the answer")

      # The engine answered in full, but its thread view has not folded in
      # the reply just published: the read is complete and, for it, the
      # answer is not in the conversation yet.
      post = %{root: root, replies: [], focus: nil, complete: true}

      # The reply stays where it was drawn, and the read is asked again
      # rather than taken as the thread.
      assert PostLive.thread(post, %{root: root, replies: [sent], sent_keys: [sent["key"]]}) ==
               {root, [sent], false, true}
    end

    test "is drawn at once from an unfinished read that carries it" do
      root = msg(@alice, "%sent-unfinished-root=.sha256", "the post")
      drawn = msg(@alice, "%sent-unfinished-drawn=.sha256", "already here")
      sent = msg(@alice, "%sent-unfinished=.sha256", "the answer")

      # The engine ran out of its budget, but the read carries the reply
      # this page published: it goes on the page now, not after the retry
      # timer has waited for the view to catch up.
      post = %{root: root, replies: [drawn, sent], focus: nil, complete: false}

      assert PostLive.thread(post, %{root: root, replies: [drawn], sent_keys: [sent["key"]]}) ==
               {root, [drawn, sent], false, false}
    end

    test "is let go of once a read carries it" do
      root = msg(@alice, "%sent-read-root=.sha256", "the post")
      sent = msg(@alice, "%sent-read=.sha256", "the answer")
      post = %{root: root, replies: [sent], focus: nil, complete: true}

      assert PostLive.thread(post, %{root: root, replies: [sent], sent_keys: [sent["key"]]}) ==
               {root, [sent], false, false}
    end

    test "is remembered and re-read when the engine takes it", %{conn: conn} do
      key = Base.url_encode64("%sent-remember=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)
      seed_thread(view, msg(@alice, key, "the post"), [])

      send(view.pid, {:reply_done, {:ok, "%sent-remember-answer=.sha256"}})
      _ = render(view)

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.sent_keys == ["%sent-remember-answer=.sha256"]
      # The reply is remembered and the page reads the thread at once. A
      # read that does not carry it yet leaves a retry armed instead of
      # waiting on a broadcast that may never come.
      assert is_reference(assigns.thread_retry)
    end

    test "is looked for again within a second, never half a minute", %{conn: conn} do
      key = Base.url_encode64("%sent-brisk=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      # A reply this page published that no read carries yet.
      seed_thread(view, msg(@alice, key, "the post"), [],
        sent_keys: ["%sent-brisk-answer=.sha256"]
      )

      delays =
        Enum.map(1..8, fn _ ->
          send(view.pid, :retry_thread)
          _ = :sys.get_state(view.pid)
          :sys.get_state(view.pid).socket.assigns.thread_retry_ms
        end)

      # The ask comes a few times a second at first, and the wait never
      # grows past a second: the answer shows as soon as the engine folds
      # it in, not after a doubling ladder has climbed to half a minute.
      assert hd(delays) <= 750
      assert Enum.max(delays) <= 1_000
    end

    test "is let go of once its hold runs out", %{conn: conn} do
      key = Base.url_encode64("%sent-give-up=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      # An answer published long enough ago that its hold is over, and that
      # no read has carried: the reads keep missing it.
      seed_thread(view, msg(@alice, key, "the post"), [],
        sent_keys: ["%sent-give-up-answer=.sha256"],
        sent_since: System.monotonic_time(:millisecond) - 600_000
      )

      send(view.pid, :retry_thread)
      _ = render(view)

      # The page stops waiting on it rather than asking for it on its slow
      # timer for as long as it is open: the read's own answer stands.
      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.sent_keys == []
      assert assigns.sent_since == nil
    end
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

  # A reply runs in its own task so the thread keeps rendering while the
  # engine takes it. Wait the box out of its sending state rather than
  # sleeping a fixed span.
  defp wait_for_reply_answer(view, tries \\ 100) do
    html = render(view)

    if tries > 0 and html =~ ~s(id="reply-status") do
      Process.sleep(10)
      wait_for_reply_answer(view, tries - 1)
    else
      html
    end
  end

  describe "replying" do
    test "a reply is held down while the engine takes it", %{conn: conn} do
      key = Base.url_encode64("%reply-held=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%reply-held=.sha256",
        "value" => %{
          "author" => @alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "the thing"}
        }
      }

      seed_thread(view, root, [], status: :ok, self_id: "@me=.ed25519")
      render_change(view, "reply-draft", %{"body" => "the answer"})

      # The press is answered by the button taking the hold: the answer
      # is on its way, and a second press in the meantime is a duplicate
      # rather than a second reply.
      html = view |> form("#reply-form", %{}) |> render_submit()
      assert html =~ ~r/disabled=""\s*>\s*Replying…/
      assert html =~ ~s(id="reply-status")
      assert html =~ "It stays in the box until it goes through."
      # The box is held, not emptied: the words stay on screen for the wait.
      assert html =~ ~s(readonly="")

      # The engine is off under test, so the publish refuses: the box
      # keeps what was written, the reason is said, and the button is
      # back in reach for a retry.
      html = wait_for_reply_answer(view)
      assert html =~ "Still connecting. Try again in a moment."
      assert html =~ "the answer"
      refute html =~ ~r/disabled=""\s*>\s*Replying…/
    end

    test "a slow store says why the wait is long", %{conn: conn} do
      key = Base.url_encode64("%reply-slow=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(view, msg(@alice, "%reply-slow=.sha256", "the thing"), [],
        status: :ok,
        self_id: "@me=.ed25519",
        reply_body: "the answer",
        reply_pending: true
      )

      # The wait has run on, so the page says why: the store is behind.
      refute render(view) =~ ~s(id="reply-slow")
      send(view.pid, :reply_slow)
      html = render(view)

      assert html =~ ~s(id="reply-status")
      assert html =~ "The store is slow just now. Your reply is still going out."
      # The box stays held and read-only, and nothing says the reply failed.
      assert html =~ ~s(readonly="")
      refute html =~ "Reply failed."
    end

    test "each engine refusal says what it refused", %{conn: conn} do
      key = Base.url_encode64("%refusal-root=.sha256", padding: false)

      for {text, expected} <- [
            {"encoded message must not be larger than 8192 bytes (this one is 9000)",
             "This reply is too long for the store."},
            {"this node holds your feed to sequence 3 but it reaches 5 elsewhere; " <>
               "publishing is paused until it has caught up",
             "The store has not caught up with your feed."}
          ] do
        {:ok, view, _html} = live(conn, "/post/" <> key)

        seed_thread(view, msg(@alice, "%refusal-root=.sha256", "the thing"), [],
          status: :ok,
          self_id: "@me=.ed25519",
          reply_body: "the answer",
          reply_pending: true
        )

        send(view.pid, {:reply_done, {:error, %{"name" => "Error", "message" => text}}})
        html = wait_for_reply_answer(view)

        assert html =~ expected
        refute html =~ "Reply failed."
      end
    end

    test "a reply the task cannot finish still answers", %{conn: conn} do
      key = Base.url_encode64("%raise-reply=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => nil,
        "value" => %{
          "author" => @alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "the thing"}
        }
      }

      seed_thread(view, root, [], status: :ok, self_id: "@me=.ed25519")

      # A root the store cannot name raises inside the task. The box must
      # come back up and point at the thread, because a crash does not say
      # the reply stayed here.
      view |> form("#reply-form", %{"body" => "the answer"}) |> render_submit()
      html = wait_for_reply_answer(view)

      assert html =~ "Look at the thread before you send it again"
      refute :sys.get_state(view.pid).socket.assigns.reply_pending
    end

    test "a reply is what the form posted, not the draft a debounce left behind", %{
      conn: conn
    } do
      key = Base.url_encode64("%reply-late-draft=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(view, msg(@alice, "%reply-late-draft=.sha256", "the thing"), [],
        status: :ok,
        self_id: "@me=.ed25519"
      )

      # The last keystroke never reached the page: the box holds more than
      # the draft the assigns know about.
      render_change(view, "reply-draft", %{"body" => "the ans"})

      html = view |> form("#reply-form", %{"body" => "the answer"}) |> render_submit()
      assert html =~ "Replying…"
      refute html =~ "Nothing to reply."

      # The publish was handed the posted text, which is also what the
      # box keeps when the engine refuses it.
      _html = wait_for_reply_answer(view)
      assert :sys.get_state(view.pid).socket.assigns.reply_body == "the answer"
    end

    test "a reply can answer one reply instead of the whole thread", %{conn: conn} do
      alice = @alice
      key = "%reply-pick=.sha256"
      {:ok, view, _html} = live(conn, "/post/" <> Base.url_encode64(key, padding: false))

      answer = msg(alice, "%reply-pick-answer=.sha256", "the first answer", 1_700_000_060_000)

      seed_thread(
        view,
        msg(alice, key, "the post"),
        [answer],
        status: :ok,
        self_id: "@me=.ed25519",
        profiles: %{alice => %{name: "Alice Smith", image: nil}}
      )

      # Nothing is picked yet: the composer answers the thread.
      refute render(view) =~ ~s(id="reply-target")

      html = view |> element(~s(button[phx-click="reply-to"])) |> render_click()

      assert html =~ ~s(id="reply-target")
      assert html =~ "Replying to"
      assert html =~ "Alice Smith"
      assert html =~ ~s(aria-pressed="true")

      # The press is what asks for the composer: the target carries the
      # focus mark so the box comes into view and takes the caret.
      assert html =~ ~s(data-focus="true")

      # The way back to the thread is right there in the composer.
      html = view |> element(~s(#reply-target button[phx-click="reply-root"])) |> render_click()
      refute html =~ ~s(id="reply-target")
    end

    test "a page opened at a reply answers that reply" do
      root = msg(@alice, "%reply-default-root=.sha256", "the post")
      answer = msg(@alice, "%reply-default-answer=.sha256", "the answer")

      # The composer's default target is the message the page opened at,
      # while that message is a reply in the thread, so the answer nests
      # under it wherever the thread is read.
      assert PostLive.live_reply_key(answer["key"], [answer]) == answer["key"]

      # Opened at the head, or at a message no longer on the page: the
      # thread, as before.
      assert PostLive.live_reply_key(root["key"], [answer]) == nil
      assert PostLive.live_reply_key("%reply-default-gone=.sha256", [answer]) == nil
      assert PostLive.live_reply_key(nil, [answer]) == nil
    end

    test "the reply box opens the mention popup", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%reply-mentions=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%reply-mentions=.sha256",
        "value" => %{
          "author" => alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "seedit"}
        }
      }

      # Engine is off under test, so the thread mounts empty and the
      # reply form stays hidden. Seed the root and a named profile.
      seed_thread(view, root, [], profiles: %{alice => %{name: "Alice Smith", image: nil}})

      html = render(view)
      assert html =~ ~s(id="reply-body")
      assert html =~ ~s(phx-hook="Mentions")
      assert html =~ ~s(data-draft-event="reply-draft")

      html = render_click(view, "mention-query", %{"q" => "ali"})
      assert html =~ ~s(id="mention-list")
      assert html =~ "Alice Smith"
      assert html =~ ~s(data-id=") <> alice

      # no match retires the popup rather than rendering an empty box
      html = render_click(view, "mention-query", %{"q" => "zzzz"})
      refute html =~ ~s(id="mention-list")

      html = render_click(view, "mention-close", %{})
      refute html =~ ~s(id="mention-list")
    end
  end

  describe "profiles on a thread" do
    test "profile fill-ins survive a payload that no longer carries them", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%profile-keep=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%profile-keep=.sha256",
        "value" => %{
          "author" => alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "keep me"}
        }
      }

      seed_thread(view, root, [], profiles: %{alice => %{name: "Alice Smith", image: nil}})
      assert render(view) =~ "Alice Smith"

      # A finalize evicts profile ids outside its window from the payload —
      # here the payload's profiles map comes back empty (and the snapshot
      # it re-reads carries nothing either, engine off under test). The
      # avatar it already showed must not flicker back to an identicon.
      send(view.pid, {HighWire.Timeline, :updated, %{profiles: %{}}})
      _ = render(view)

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.profiles == %{alice => %{name: "Alice Smith", image: nil}}
    end
  end

  describe "likes" do
    test "Heart.toggle flips the like state locally" do
      assigns = %{my_likes: [], like_counts: %{}, likes_by: %{}, self_id: "@me=.ed25519"}
      key = "%k=.sha256"

      on = Heart.toggle(assigns, key)
      assert on[:my_likes] == [key]
      assert on[:like_counts] == %{key => 1}
      assert on[:likes_by] == %{key => ["@me=.ed25519"]}

      off = Heart.toggle(Map.merge(assigns, Map.new(on)), key)
      assert off[:my_likes] == []
      assert off[:like_counts] == %{}
      assert off[:likes_by] == %{}
    end

    test "a refused like leaves no phantom heart behind", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%like-root=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%like-root=.sha256",
        "value" => %{
          "author" => alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "the thing"}
        }
      }

      seed_thread(view, root, [])
      html = render(view)
      assert html =~ ~s(aria-label="Like")

      # The press fills the heart at once and holds the pill down: the
      # reader's own like is shown before the engine has answered.
      held = element(view, ~s(button[aria-label="Like"])) |> render_click()
      assert held =~ ~s(aria-pressed="true")
      assert held =~ ~r/phx-click="like"[^>]*disabled/

      # The engine is off under test, so the publish refuses: the
      # optimistic fill must revert to the re-read thread instead of
      # lingering as a heart that never happened, and the reader is told.
      html = wait_for_like_answer(view)
      refute html =~ ~s(aria-pressed="true")
      assert html =~ "That like didn&#39;t go through"

      # That re-read finds nothing in the engine-off test store; a nil
      # fetch must not blank a thread already on screen, so the reader
      # keeps the post they were reading and only the heart reverts.
      assert html =~ "the thing"
      refute html =~ "not in the local store"
    end

    test "a like the task cannot finish still answers", %{conn: conn} do
      key = Base.url_encode64("%raise-root=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%raise-root=.sha256",
        "value" => %{
          "author" => @alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "the thing"}
        }
      }

      seed_thread(view, root, [])

      # A key the store cannot take raises inside the task. The pill must
      # come back up and say so, rather than stay held for as long as the
      # page is open.
      render_click(view, "like", %{"key" => nil})
      html = wait_for_like_answer(view)

      assert html =~ "That like didn&#39;t go through"
      assert MapSet.size(:sys.get_state(view.pid).socket.assigns.like_pending) == 0
    end

    test "each engine refusal on a like names what stopped it", %{conn: conn} do
      key = Base.url_encode64("%like-refusal=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      root = %{
        "key" => "%like-refusal=.sha256",
        "value" => %{
          "author" => @alice,
          "timestamp" => 1_700_000_000_000,
          "content" => %{"type" => "post", "text" => "the thing"}
        }
      }

      seed_thread(view, root, [])

      for {text, expected} <- [
            {"encoded message must not be larger than 8192 bytes (this one is 9000)",
             "the store refused it as too large"},
            {"this node holds your feed to sequence 3 but it reaches 5 elsewhere; " <>
               "publishing is paused until it has caught up",
             "the store has not caught up with your feed"},
            {"no such feed", "no such feed"}
          ] do
        send(
          view.pid,
          {:like_done, "%like-refusal=.sha256", {:error, %{"name" => "Error", "message" => text}}}
        )

        html = render(view)

        assert html =~ expected
        refute html =~ "That like didn&#39;t go through. Try again."
      end
    end
  end

  describe "messages without text" do
    test "a message with no text renders a sentence describing it", %{conn: conn} do
      jeremy = "@0W1ekqmNIN4e1IsAWBM1Kft6w5w86BMUdPO2M0SO83I=.ed25519"
      silvia = "@SS47qSh5M6HsOZOAGzeQDG0s0G1dXbSzLsQWML7Cfzo=.ed25519"
      key = Base.url_encode64("%block-thread=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      # The root is a contact edit — no body text at all — with a reply
      # that is a textless post carrying only a channel.
      root = %{
        "key" => "%block-thread=.sha256",
        "value" => %{
          "author" => jeremy,
          "timestamp" => 1_700_000_000_000,
          "content" => %{
            "type" => "contact",
            "contact" => silvia,
            "blocking" => true,
            "about" => %{"name" => "Szilvia"}
          }
        }
      }

      reply = %{
        "key" => "%channel-reply=.sha256",
        "value" => %{
          "author" => jeremy,
          "timestamp" => 1_700_000_060_000,
          "content" => %{"type" => "post", "channel" => "drama"}
        }
      }

      seed_thread(view, root, [reply])
      html = render(view)

      # the name rides the contact edit itself, so it shows even though no
      # profile for the target was ever fetched — on a chip that links to
      # that feed's profile, with its own avatar, so the reader can look
      # them over and block them for themselves
      assert html =~ "blocked"
      assert html =~ "Szilvia"
      assert html =~ "/profile?id=" <> URI.encode_www_form(silvia)
      assert html =~ "/identicon/" <> Base.encode16(silvia, case: :lower)

      # the chip carries the avatar component's own div, so the sentence
      # must not be a <p>: the HTML parser closes a p at the div and the
      # avatar and name fall out of the sentence in the browser
      refute html =~ ~s(<p class="text-sm italic text-sub)

      # the reply is a textless post, so it describes itself too
      assert html =~ "posted in #drama"
    end
  end

  describe "the rail" do
    test "the rail opens on the thread; the top bar's icon is the only way back",
         %{conn: conn} do
      key = Base.url_encode64("%rail=.sha256", padding: false)
      {:ok, _view, html} = live(conn, "/post/" <> key)

      assert html =~ "In this thread"

      # One link to the timeline is left on the page — the app icon in the
      # top bar — and the rail opens where the timeline's first label opens.
      assert html =~ ~s(id="rail-timeline")
      assert length(:binary.matches(html, ~s(href="/"))) == 1
    end

    test "the rail counts the replies the thread model seats", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%rail-count=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(view, msg(alice, "%rail-count=.sha256", "the post"), [
        msg(alice, "%rail-count-one=.sha256", "the answer", 1_700_000_060_000),
        msg(alice, "%rail-count-two=.sha256", "the other answer", 1_700_000_120_000)
      ])

      assert render(view) =~ "a few replies"
    end

    test "the rail says so when a thread has no replies yet", %{conn: conn} do
      key = Base.url_encode64("%rail-empty=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(view, msg(@alice, "%rail-empty=.sha256", "the post"), [])

      assert render(view) =~ "no replies"
    end
  end

  describe "message anchors" do
    test "every message on the page has a place of its own", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%anchors=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(
        view,
        msg(alice, "%anchors=.sha256", "the post"),
        [msg(alice, "%anchor-reply=.sha256", "the answer")]
      )

      html = render(view)

      # The anchor is the message key as url-safe base64 — the encoding
      # the route takes — because raw ids carry "/" and "=" and belong in
      # neither a DOM id nor a path segment.
      assert html =~ ~s(id=") <> dom_id("%anchors=.sha256") <> ~s(")
      assert html =~ ~s(id=") <> dom_id("%anchor-reply=.sha256", :reply) <> ~s(")
    end
  end

  describe "the people on a thread" do
    test "every liker on the thread links to their profile", %{conn: conn} do
      alice = @alice
      likers = for i <- 1..6, do: "@liker#{i}=.ed25519"
      key = Base.url_encode64("%many-likes=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(
        view,
        msg(alice, "%many-likes=.sha256", "the post"),
        [msg(alice, "%many-likes-reply=.sha256", "the answer")],
        likes_by: %{
          "%many-likes=.sha256" => likers,
          "%many-likes-reply=.sha256" => likers
        }
      )

      html = render(view)

      # The root and the reply each show every one of their likers — all
      # six, not the first four with the rest cut off — and each face
      # opens that person's profile.
      for id <- likers do
        href = ~s(href="/profile?id=#{URI.encode_www_form(id)}")

        assert length(:binary.matches(html, href)) == 2,
               "expected #{id} on the root and the reply"
      end
    end

    test "the root and reply authors' faces open their profiles", %{conn: conn} do
      alice = @alice
      bob = "@bob:.ed25519"
      key = Base.url_encode64("%face-thread=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(
        view,
        msg(alice, "%face-thread=.sha256", "the post"),
        [msg(bob, "%face-reply=.sha256", "the answer")],
        profiles: %{
          alice => %{name: "Alice", image: nil},
          bob => %{name: "Bob", image: nil}
        }
      )

      html = render(view)

      # Each author's face leads where their name already led. The thread
      # rail lists them both once more, so three links per author — and
      # the face carries the name itself, which is how it can be found.
      for {id, name} <- [{alice, "Alice"}, {bob, "Bob"}] do
        href = ~s(href="/profile?id=#{URI.encode_www_form(id)}")
        assert html =~ ~s(aria-label="#{name}")

        assert length(:binary.matches(html, href)) == 3,
               "expected rail, name and face for #{name}"
      end
    end
  end

  describe "landing on a message" do
    test "the message the feed opened is the one brought into view", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%land-on=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(
        view,
        msg(alice, "%land-on=.sha256", "the post"),
        [
          msg(alice, "%land-reply-one=.sha256", "the answer", 1_700_000_060_000),
          msg(alice, "%land-reply-two=.sha256", "the other answer", 1_700_000_120_000)
        ],
        focus_key: "%land-reply-one=.sha256"
      )

      html = render(view)

      # The hook that brings a message into view rides that message and no
      # other, so the browser scrolls to the one the reader clicked — not
      # to the head of the thread it belongs to.
      assert html =~ ~r/id="#{dom_id("%land-reply-one=.sha256", :reply)}"[^>]*phx-hook="LandOn"/
      refute html =~ ~r/id="#{dom_id("%land-reply-two=.sha256", :reply)}"[^>]*phx-hook/
      refute html =~ ~r/id="#{dom_id("%land-on=.sha256", :root)}"[^>]*phx-hook/
    end

    test "the thread marks the message it ends with", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%thread-end=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(
        view,
        msg(alice, "%thread-end=.sha256", "the post"),
        [
          msg(alice, "%thread-end-one=.sha256", "the answer", 1_700_000_060_000),
          msg(alice, "%thread-end-two=.sha256", "the other answer", 1_700_000_120_000)
        ]
      )

      html = render(view)

      # Exactly one message carries the mark — the last reply — and the
      # landing takes it as the end of the thread: the scroll stops there
      # and never shows what follows the thread.
      assert html =~ ~r/id="#{dom_id("%thread-end-two=.sha256", :reply)}"[^>]*data-thread-end/
      refute html =~ ~r/id="#{dom_id("%thread-end-one=.sha256", :reply)}"[^>]*data-thread-end/
      refute html =~ ~r/id="#{dom_id("%thread-end=.sha256", :root)}"[^>]*data-thread-end/
      assert length(:binary.matches(html, "data-thread-end")) == 1
    end

    test "a thread without replies ends at the root", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%root-end=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      seed_thread(view, msg(alice, "%root-end=.sha256", "the post"), [])

      html = render(view)

      assert html =~ ~r/id="#{dom_id("%root-end=.sha256", :root)}"[^>]*data-thread-end/
      assert length(:binary.matches(html, "data-thread-end")) == 1
    end

    test "a page opened at the thread head brings nothing into view", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%head-on=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      # The root opens at the top, where every post has always opened:
      # nothing is dragged into view for a reader who has not asked.
      seed_thread(
        view,
        msg(alice, "%head-on=.sha256", "the post"),
        [msg(alice, "%head-reply=.sha256", "the answer")],
        focus_key: nil
      )

      refute render(view) =~ ~s(phx-hook="LandOn")
    end

    test "a page opened at a reply targets it without taking the landing", %{conn: conn} do
      alice = @alice
      key = Base.url_encode64("%arrive-reply=.sha256", padding: false)
      {:ok, view, _html} = live(conn, "/post/" <> key)

      answer = msg(alice, "%arrive-reply-answer=.sha256", "the answer")

      seed_thread(
        view,
        msg(alice, "%arrive-reply=.sha256", "the post"),
        [answer],
        focus_key: answer["key"],
        reply_key: answer["key"],
        profiles: %{alice => %{name: "Alice Smith", image: nil}}
      )

      html = render(view)

      # The target an arrival picks (its decision is covered by
      # restored_reply_key below) renders without the focus mark: the
      # composer stays where it is instead of scrolling itself into view
      # and opening the keyboard.
      assert html =~ ~s(id="reply-target")
      assert html =~ ~s(data-target="#{answer["key"]}")
      assert html =~ ~s(data-focus="false")
    end

    test "the composer's target on arrival is the draft's branch, else the opened reply" do
      root = msg(@alice, "%arrive-decision-root=.sha256", "the post")
      answer = msg(@alice, "%arrive-decision-answer=.sha256", "the answer")

      # A saved draft comes back under the branch it was written under.
      assert PostLive.restored_reply_key(%{"branch" => answer["key"]}, nil, [answer]) ==
               answer["key"]

      # That branch wins over the message the path named.
      assert PostLive.restored_reply_key(%{"branch" => answer["key"]}, root["key"], [answer]) ==
               answer["key"]

      # A branch no longer in the thread leaves the composer on the thread.
      assert PostLive.restored_reply_key(%{"branch" => "%arrive-decision-gone=.sha256"}, nil, [
               answer
             ]) == nil

      # With no draft at all, the page answers the reply it opened at, and
      # the thread when it opened at the head or at nothing it can name.
      assert PostLive.restored_reply_key(nil, answer["key"], [answer]) == answer["key"]
      assert PostLive.restored_reply_key(nil, root["key"], [answer]) == nil
      assert PostLive.restored_reply_key(nil, nil, [answer]) == nil
    end
  end

  # Engine off under test, so a thread mounts empty and no focus
  # resolves. These tests are about what the page does with a thread it
  # already has, so they seed root, replies and focus straight into the
  # assigns, recording their old values in __changed__ so the next
  # render computes a diff instead of serving the cached tree.
  defp seed_thread(view, root, replies, extra \\ []) do
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      assigns = socket.assigns
      values = [root: root, replies: replies, not_found: false] ++ extra

      changed =
        Enum.reduce(values, assigns.__changed__, fn {key, _value}, acc ->
          Map.put(acc, key, Map.get(assigns, key))
        end)

      assigns =
        values
        |> Enum.reduce(assigns, fn {key, value}, acc -> Map.put(acc, key, value) end)
        |> Map.put(:__changed__, changed)

      %{state | socket: %{socket | assigns: assigns}}
    end)

    send(view.pid, :nudge)
    view
  end

  defp msg(author, key, text, at \\ 1_700_000_000_000) do
    %{
      "key" => key,
      "value" => %{
        "author" => author,
        "timestamp" => at,
        "content" => %{"type" => "post", "text" => text}
      }
    }
  end

  defp dom_id(key, which \\ :root),
    do:
      (case which do
         :root -> "msg-root-"
         :reply -> "msg-reply-"
       end) <> Base.url_encode64(key, padding: false)
end
