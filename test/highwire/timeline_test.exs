defmodule HighWire.TimelineTest do
  @moduledoc false

  # These drive Timeline's callbacks as plain function calls on fixture
  # state, and several of those paths broadcast on the shared timeline
  # topic and write the shared profile/contact tables — payloads that a
  # concurrently-mounted live view would take for real updates. The
  # broadcast-asserting cases subscribe to that same topic and need it
  # quiet, so: never async.
  use ExUnit.Case, async: false

  alias HighWire.Blob
  alias HighWire.Chess.Game
  alias HighWire.SSB.Client
  alias HighWire.SSB.MessageIndex
  alias HighWire.SSB.Profile
  alias HighWire.Timeline

  # A feed message carrying `content` for the given author/key.
  defp msg(author, key, timestamp, content) do
    %{
      "key" => key,
      "value" => %{"author" => author, "timestamp" => timestamp, "content" => content}
    }
  end

  defp vote(author, key, timestamp, vote_props) do
    msg(author, key, timestamp, Map.put(vote_props, "type", "vote"))
  end

  # Polls `fun` until it answers true, or the budget runs out. A worker
  # spawned by a callback answers on its own schedule, so a case that
  # proves what it did must not pin the immediate next message.
  defp eventual(fun, tries \\ 100) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(20)
        eventual(fun, tries - 1)
    end
  end

  # Answers Client.stream/4-shaped calls without a network and records
  # them, so tests can prove which connection a stream opened on; the
  # first contacts item boots the feed streams through this. Client
  # calls are recorded too (blobs.want, profile avatar) and reply with
  # a plain {:ok, nil} — the avatar fetch misses, which is what a want
  # test wants: no profiles fetched, only blob refs.
  defmodule FakeClient do
    @moduledoc false
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)

    def streams(client), do: GenServer.call(client, :streams)

    def calls(client), do: GenServer.call(client, :calls)

    @impl true
    def init(_), do: {:ok, {[], []}}

    @impl true
    def handle_call({:stream, name, args, _subscriber}, _from, {streams, calls}) do
      {:reply, {:ok, make_ref()}, {[{name, args} | streams], calls}}
    end

    def handle_call({:call, ["publish"], args}, _from, {streams, calls}) do
      {:reply, {:ok, %{"key" => "%published=.sha256"}}, {streams, [{["publish"], args} | calls]}}
    end

    # A publish's answer goes back as a message (Client.ask/3): the reply
    # reaches the caller that asked, whenever the engine sends it.
    def handle_call({:ask, ["publish"], args, from}, _from, {streams, calls}) do
      GenServer.reply(from, {:ok, %{"key" => "%published=.sha256"}})
      {:reply, :ok, {streams, [{["publish"], args} | calls]}}
    end

    def handle_call({:ask, name, args, from}, _from, {streams, calls}) do
      GenServer.reply(from, {:ok, nil})
      {:reply, :ok, {streams, [{name, args} | calls]}}
    end

    def handle_call({:call, name, args}, _from, {streams, calls}) do
      {:reply, {:ok, nil}, {streams, [{name, args} | calls]}}
    end

    def handle_call(:streams, _from, {streams, _calls} = state) do
      {:reply, Enum.reverse(streams), state}
    end

    def handle_call(:calls, _from, {_streams, calls} = state) do
      {:reply, Enum.reverse(calls), state}
    end
  end

  describe "publish content builders" do
    test "post content is type + text" do
      assert Timeline.post_content("hi") == %{"type" => "post", "text" => "hi"}
    end

    test "reply content carries root and branch" do
      assert Timeline.reply_content("%root=.sha256", "%parent=.sha256", "yo") == %{
               "type" => "post",
               "text" => "yo",
               "root" => "%root=.sha256",
               "branch" => "%parent=.sha256"
             }
    end

    test "reply content carries the thread's channel when it has one" do
      content = Timeline.reply_content("%root=.sha256", "%parent=.sha256", "yo", "music")

      # Other clients file a reply under the root's channel; a reply that
      # drops it reads outside the thread it answers.
      assert content["channel"] == "music"

      for channel <- [nil, ""] do
        refute Map.has_key?(
                 Timeline.reply_content("%root=.sha256", "%parent=.sha256", "yo", channel),
                 "channel"
               )
      end
    end

    test "vote content matches this network's production shape" do
      assert Timeline.vote_content("%target=.sha256", 1) == %{
               "type" => "vote",
               "vote" => %{
                 "link" => "%target=.sha256",
                 "value" => 1,
                 "expression" => "like"
               }
             }
    end

    test "contact content toggles following" do
      assert Timeline.contact_content("@peer.ed25519", true) == %{
               "type" => "contact",
               "contact" => "@peer.ed25519",
               "following" => true
             }

      assert Timeline.contact_content("@peer.ed25519", false)["following"] == false
    end

    test "block content blocks and unfollows in one message; unblock only unblocks" do
      assert Timeline.block_content("@peer.ed25519", true) == %{
               "type" => "contact",
               "contact" => "@peer.ed25519",
               "following" => false,
               "blocking" => true
             }

      # unblocking clears the block and mints nothing: the reader decides
      # about following separately
      assert Timeline.block_content("@peer.ed25519", false) == %{
               "type" => "contact",
               "contact" => "@peer.ed25519",
               "blocking" => false
             }
    end

    test "about content names the feed and carries only the fields sent" do
      id = "@peer.ed25519"

      assert Timeline.about_content(id, %{"name" => "Our alias"}) == %{
               "type" => "about",
               "about" => id,
               "name" => "Our alias"
             }

      # An emptied field rides along — it is the take-back, not a
      # missing key.
      assert Timeline.about_content(id, %{"name" => ""}) == %{
               "type" => "about",
               "about" => id,
               "name" => ""
             }

      assert Timeline.about_content(id, %{"description" => "short bio", "name" => "n"}) == %{
               "type" => "about",
               "about" => id,
               "name" => "n",
               "description" => "short bio"
             }

      # The picture rides along the same way, in the shape an about's
      # image carries — the ref as a message link, null when it is
      # taken back.
      assert Timeline.about_content(id, %{"image" => %{"link" => "&img=.sha256"}}) == %{
               "type" => "about",
               "about" => id,
               "image" => %{"link" => "&img=.sha256"}
             }

      assert Timeline.about_content(id, %{"image" => nil}) == %{
               "type" => "about",
               "about" => id,
               "image" => nil
             }
    end

    test "pub content names the address a redeemed invite announced" do
      assert Timeline.pub_content("pub.example.org", 8008, "@pub=.ed25519") == %{
               "type" => "pub",
               "address" => %{
                 "host" => "pub.example.org",
                 "port" => 8008,
                 "key" => "@pub=.ed25519"
               }
             }
    end
  end

  describe "private content" do
    alias HighWire.SSB.PrivateBox

    defp keypair, do: :enacl.crypto_sign_ed25519_keypair()
    defp feed_id(%{public: pk}), do: "@" <> Base.encode64(pk) <> ".ed25519"

    test "boxing seals the content and carries recps inside" do
      kp = keypair()
      recipient = feed_id(kp)

      assert {:ok, box} =
               Timeline.private_content(Timeline.post_content("secret plans"), [recipient])

      assert PrivateBox.private?(box)
      refute box =~ "secret plans"

      assert {:ok, json} = PrivateBox.decrypt(box, kp.secret)

      assert %{"recps" => [^recipient], "type" => "post", "text" => "secret plans"} =
               Jason.decode!(json)
    end

    test "a reply's root and branch survive the box" do
      kp = keypair()
      content = Timeline.reply_content("%root=.sha256", "%branch=.sha256", "answer")

      assert {:ok, box} = Timeline.private_content(content, [feed_id(kp)])
      assert {:ok, json} = PrivateBox.decrypt(box, kp.secret)

      assert %{
               "root" => "%root=.sha256",
               "branch" => "%branch=.sha256",
               "text" => "answer"
             } = Jason.decode!(json)
    end

    test "a vote keeps its value through the box" do
      kp = keypair()

      assert {:ok, box} =
               Timeline.private_content(Timeline.vote_content("%t=.sha256", 0), [feed_id(kp)])

      assert {:ok, json} = PrivateBox.decrypt(box, kp.secret)
      assert %{"type" => "vote", "vote" => %{"value" => 0}} = Jason.decode!(json)
    end

    test "no recipients is refused rather than boxed for nobody" do
      assert Timeline.private_content(Timeline.post_content("hi"), []) ==
               {:error, :no_recipients}

      assert Timeline.private_recipients([]) == {:error, :no_recipients}
    end

    test "more recipients than a box carries is refused, not trimmed" do
      ids = for _ <- 1..9, do: feed_id(keypair())

      assert Timeline.private_recipients(ids) ==
               {:error, {:too_many_recipients, 9, 7}}

      # Nothing is sealed either: a box that silently left people out
      # would read as delivered to everyone who could open it.
      assert Timeline.private_content(Timeline.post_content("hi"), ids) ==
               {:error, {:too_many_recipients, 9, 7}}
    end

    test "duplicate recipients collapse, and non-binaries drop" do
      a = feed_id(keypair())
      b = feed_id(keypair())
      assert {:ok, kept} = Timeline.private_recipients([a, a, nil, b, 42])
      assert kept == [a, b]
    end
  end

  describe "vote_link/1" do
    test "nested vote shape (what this network publishes)" do
      c = %{"type" => "vote", "vote" => %{"link" => "%a=.sha256", "value" => 1}}
      assert Timeline.vote_link(c) == "%a=.sha256"
    end

    test "classic js-client value shape" do
      c = %{"type" => "vote", "value" => %{"link" => "%b=.sha256", "value" => 1}}
      assert Timeline.vote_link(c) == "%b=.sha256"
    end

    test "flat link shape" do
      assert Timeline.vote_link(%{"type" => "vote", "link" => "%c=.sha256"}) == "%c=.sha256"
    end

    test "non-votes and malformed votes are nil" do
      assert Timeline.vote_link(%{"type" => "post"}) == nil
      assert Timeline.vote_link(%{"type" => "vote", "vote" => %{}}) == nil
    end
  end

  describe "likes_state/3 pipeline" do
    test "one like per author; the latest vote per author wins" do
      msgs = [
        vote("a1", "%v1", 1_000, %{"vote" => %{"link" => "%t", "value" => 1}}),
        vote("a2", "%v2", 2_000, %{"vote" => %{"link" => "%t", "value" => 1}}),
        # a1 retracts later — both messages are in the window.
        vote("a1", "%v3", 3_000, %{"vote" => %{"link" => "%t", "value" => 0}})
      ]

      likes = Timeline.likes_state(msgs)

      assert Timeline.like_counts(likes) == %{"%t" => 1}
      assert Timeline.my_likes(likes, "a1") == []
      assert Timeline.my_likes(likes, "a2") == ["%t"]
      assert Timeline.my_likes(likes, "nobody") == []
    end

    test "latest wins by timestamp even when the list order differs" do
      older = vote("a1", "%v1", 1_000, %{"vote" => %{"link" => "%t", "value" => 0}})
      newer = vote("a1", "%v2", 2_000, %{"vote" => %{"link" => "%t", "value" => 1}})

      likes = Timeline.likes_state([newer, older])

      assert Timeline.like_counts(likes) == %{"%t" => 1}
      assert Timeline.my_likes(likes, "a1") == ["%t"]
    end

    test "counts all three vote shapes together" do
      msgs = [
        vote("a1", "%v1", 1_000, %{"vote" => %{"link" => "%t", "value" => 1}}),
        vote("a2", "%v2", 2_000, %{"value" => %{"link" => "%t", "value" => 1}}),
        vote("a3", "%v3", 3_000, %{"link" => "%t"})
      ]

      assert Timeline.likes_state(msgs) |> Timeline.like_counts() == %{"%t" => 3}
    end

    test "non-vote messages never enter the state" do
      msgs = [msg("a1", "%v1", 1_000, %{"type" => "post", "text" => "hi"})]

      assert Timeline.likes_state(msgs) == %{}
    end

    test "like_authors lists positive voters newest-first, retractions out" do
      msgs = [
        vote("a1", "%v1", 1_000, %{"vote" => %{"link" => "%t", "value" => 1}}),
        vote("a2", "%v2", 2_000, %{"vote" => %{"link" => "%t", "value" => 1}}),
        # a1 takes it back — the voter disappears from the list.
        vote("a1", "%v3", 3_000, %{"vote" => %{"link" => "%t", "value" => 0}}),
        vote("a3", "%v4", 4_000, %{"vote" => %{"link" => "%u", "value" => 1}})
      ]

      assert Timeline.likes_state(msgs) |> Timeline.like_authors() == %{
               "%t" => ["a2"],
               "%u" => ["a3"]
             }
    end

    test "like_authors orders voters by vote recency" do
      older = vote("a1", "%v1", 1_000, %{"vote" => %{"link" => "%t", "value" => 1}})
      newer = vote("a2", "%v2", 2_000, %{"vote" => %{"link" => "%t", "value" => 1}})

      likes = Timeline.likes_state([older, newer])

      assert Timeline.like_authors(likes) == %{"%t" => ["a2", "a1"]}
    end
  end

  describe "snapshot/1" do
    test "a timeline that does not answer in time reads as loading, not a crash" do
      # A reload can overrun the 500ms budget; the caller is a LiveView
      # mount, so an exit here would take the page down with it.
      pid = spawn(fn -> Process.sleep(:infinity) end)

      assert {:loading, payload} = Timeline.snapshot(pid)
      assert is_map(payload)

      Process.exit(pid, :kill)
    end
  end

  describe "build_feed/3" do
    # Thread factory: root nil → a rootless (own-key) post. Keys carry
    # the .sha256 suffix msg_id?/1 requires of thread root references.
    defp post(author, key, ts, root \\ nil) do
      content = %{"type" => "post", "text" => "hi"}
      content = if root, do: Map.put(content, "root", root), else: content
      msg(author, key, ts, content)
    end

    test "a post-edit collapses onto the post it revises, newest text wins" do
      root = post("@alice", "%root.sha256", 1_000)

      edit =
        msg("@alice", "%edit.sha256", 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%root.sha256",
          "text" => "revised"
        })

      assert [row] = Timeline.build_feed([root, edit], "@me", %{})
      assert row.root_key == "%root.sha256"
      assert row.msg["key"] == "%edit.sha256"
      assert row.msg["value"]["content"]["text"] == "revised"
      assert row.edited_by == ["@alice"]
      # the edit is activity on the post, so the row sits at the edit's time
      assert row.activity == 2_000
    end

    test "a corrupt message is dropped rather than crashing the feed" do
      # A value that is not a map, and a text that is not a string, both
      # raised FunctionClauseError out of the row builders. The feed must
      # still render its readable messages.
      bad_value = %{"key" => "%bad.sha256", "value" => "not-a-map", "timestamp" => 3}
      bad_text = msg("@alice", "%num.sha256", 2, %{"type" => "post", "text" => 12_345})
      good = post("@alice", "%good.sha256", 1)

      rows = Timeline.build_feed([bad_value, bad_text, good], "@me", %{})

      keys = Enum.map(rows, & &1.msg["key"])
      refute "%bad.sha256" in keys
      assert "%good.sha256" in keys
      # The numeric text became "no text" rather than a crash.
      assert "%num.sha256" in keys
    end

    test "a post with no text at all still builds a row" do
      textless = msg("@alice", "%bare.sha256", 5, %{"type" => "post"})
      assert [row] = Timeline.build_feed([textless], "@me", %{})
      assert row.msg["key"] == "%bare.sha256"
    end

    test "the newest revision wins when several edits land" do
      root = post("@alice", "%root.sha256", 1_000)

      first =
        msg("@alice", "%e1.sha256", 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%root.sha256",
          "text" => "one"
        })

      second =
        msg("@alice", "%e2.sha256", 3_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%root.sha256",
          "text" => "two"
        })

      assert [row] = Timeline.build_feed([root, first, second], "@me", %{})
      assert row.msg["value"]["content"]["text"] == "two"
      assert row.edited_by == ["@alice", "@alice"]
    end

    test "an edit of a reply joins the reply's thread, not its own row" do
      root = post("@alice", "%root.sha256", 1_000)
      reply = post("@bob", "%reply.sha256", 2_000, "%root.sha256")

      edit =
        msg("@bob", "%edit.sha256", 3_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%reply.sha256",
          "text" => "revised reply"
        })

      assert [row] = Timeline.build_feed([root, reply, edit], "@me", %{})
      assert row.root_key == "%root.sha256"

      # The revision belongs to the reply, not to the row's head: the
      # row keeps the root's text, and the note marks only the head's
      # own revisions.
      assert row.msg["key"] == "%root.sha256"
      assert row.msg["value"]["content"]["text"] == "hi"
      assert row.edited_by == []

      # The reply speaks once, at its newest wording: the revision
      # stands in for the pre-edit original in the count and the
      # preview.
      assert row.replies == 1
      assert [%{"key" => "%edit.sha256"}] = row.recent

      # The revision is still activity on the thread.
      assert row.activity == 3_000
    end

    test "an edited post is no longer its own reply" do
      root = post("@alice", "%root.sha256", 1_000)

      edit =
        msg("@alice", "%edit.sha256", 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%root.sha256",
          "text" => "revised"
        })

      assert [row] = Timeline.build_feed([root, edit], "@me", %{})

      # The pre-edit original is the row's own earlier body, not a
      # reply to it: no phantom count, no self-preview.
      assert row.replies == 0
      assert row.recent == []
    end

    test "several revisions of one reply count and preview once, newest first" do
      root = post("@alice", "%root.sha256", 1_000)
      reply = post("@bob", "%reply.sha256", 2_000, "%root.sha256")

      first =
        msg("@bob", "%e1.sha256", 3_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%reply.sha256",
          "text" => "one"
        })

      second =
        msg("@bob", "%e2.sha256", 4_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%reply.sha256",
          "text" => "two"
        })

      assert [row] = Timeline.build_feed([root, reply, first, second], "@me", %{})

      assert row.replies == 1
      assert [%{"key" => "%e2.sha256"}] = row.recent
    end

    test "an edit whose target is outside the window stands alone" do
      edit =
        msg("@alice", "%edit.sha256", 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%gone.sha256",
          "text" => "orphan"
        })

      assert [row] = Timeline.build_feed([edit], "@me", %{})
      assert row.kind == :other
    end

    test "an edit never lets one message head two rows" do
      root = post("@alice", "%root.sha256", 1_000)

      edit =
        msg("@alice", "%edit.sha256", 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%root.sha256",
          "text" => "revised"
        })

      assert [row] = Timeline.build_feed([root, edit, edit], "@me", %{})
      assert row.root_key == "%root.sha256"
    end

    test "a structured mention marks the row without the key in its text" do
      root =
        msg("@alice", "%root.sha256", 1_000, %{
          "type" => "post",
          "text" => "hey @dtBy, look at this",
          "mentions" => [%{"link" => "@dtBy=.ed25519", "name" => "dtBy"}]
        })

      assert [row] = Timeline.build_feed([root], "@dtBy=.ed25519", %{})
      assert row.mentioned?
    end

    test "a mention of a message or a blob is not a mention of us" do
      root =
        msg("@alice", "%root.sha256", 1_000, %{
          "type" => "post",
          "text" => "quoting a post",
          "mentions" => [
            %{"link" => "%other.sha256"},
            %{"link" => "&blob.sha256"}
          ]
        })

      assert [row] = Timeline.build_feed([root], "@dtBy=.ed25519", %{})
      refute row.mentioned?
    end

    test "root likes count once when the root sits in the window" do
      root = post("@alice", "%root.sha256", 1_000)
      reply = post("@bob", "%reply.sha256", 2_000, "%root.sha256")

      assert [row] = Timeline.build_feed([root, reply], "@me", %{"%root.sha256" => 2})
      assert row.likes == 2
    end

    test "mid-chain roots merge under the thread root" do
      root = post("@alice", "%root.sha256", 1_000)
      mid = post("@bob", "%mid.sha256", 2_000, "%root.sha256")
      # a client that set root to its parent instead of the thread head
      deep = post("@carol", "%deep.sha256", 3_000, "%mid.sha256")

      assert [row] = Timeline.build_feed([root, mid, deep], "@me", %{})
      assert row.root_key == "%root.sha256"
      assert row.msg["key"] == "%root.sha256"
      assert row.rooted?

      # the raw root-key count only sees mid; the label counts both posts
      assert row.replies == 2
    end

    test "a missing root never lets one message head two rows" do
      mid = post("@alice", "%mid.sha256", 2_000, "%gone.sha256")
      older = post("@bob", "%older.sha256", 1_500, "%gone.sha256")
      deep = post("@carol", "%deep.sha256", 3_000, "%mid.sha256")

      assert [row] = Timeline.build_feed([mid, older, deep], "@me", %{})
      refute row.rooted?
      assert row.root_key == "%gone.sha256"

      # newest post heads the row, and never previews itself
      assert row.msg["key"] == "%deep.sha256"
      assert Enum.map(row.recent, & &1["key"]) == ["%mid.sha256", "%older.sha256"]
      assert row.replies == 2
    end

    test "an in-window head is excluded from its own recent previews" do
      root = post("@alice", "%root.sha256", 1_000)
      reply = post("@bob", "%reply.sha256", 2_000, "%root.sha256")

      assert [row] = Timeline.build_feed([root, reply], "@me", %{})
      assert row.msg["key"] == "%root.sha256"
      assert Enum.map(row.recent, & &1["key"]) == ["%reply.sha256"]
    end

    test "cyclic roots terminate instead of hanging" do
      a = post("@alice", "%a.sha256", 1_000, "%b.sha256")
      b = post("@bob", "%b.sha256", 2_000, "%a.sha256")

      assert is_list(Timeline.build_feed([a, b], "@me", %{}))
    end

    test "contact edits group by direction: a block is not a follow" do
      follow =
        msg("@alice", "%f1.sha256", 1_000, %{
          "type" => "contact",
          "contact" => "@dave.ed25519",
          "following" => true
        })

      block =
        msg("@alice", "%b1.sha256", 2_000, %{
          "type" => "contact",
          "contact" => "@eve.ed25519",
          "blocking" => true
        })

      unfollow =
        msg("@alice", "%u1.sha256", 3_000, %{
          "type" => "contact",
          "contact" => "@frank.ed25519",
          "following" => false
        })

      # a block that also carries following: false stays a block
      both =
        msg("@alice", "%b2.sha256", 4_000, %{
          "type" => "contact",
          "contact" => "@gina.ed25519",
          "blocking" => true,
          "following" => false
        })

      # clearing a block is its own direction — it must never read as a
      # follow, which would claim a relationship the edit just refused
      unblock =
        msg("@alice", "%ub1.sha256", 5_000, %{
          "type" => "contact",
          "contact" => "@hank.ed25519",
          "blocking" => false
        })

      rows = Timeline.build_feed([follow, block, unfollow, both, unblock], "@me", %{})

      # one row per author per direction, newest edit first: both blocks
      # collapse into one row (which never claims those feeds were
      # followed), and the follow/unfollow/unblock stay distinct
      assert Enum.map(rows, &{&1.contact_action, Map.get(&1, &1.contact_action)}) == [
               {:unblocked, ["@hank.ed25519"]},
               {:blocked, ["@gina.ed25519", "@eve.ed25519"]},
               {:unfollowed, ["@frank.ed25519"]},
               {:followed, ["@dave.ed25519"]}
             ]
    end

    test "a contact row's anchor states the direction the collapse kept" do
      now = 1_700_000_000_000

      cases = [
        {"%f1.sha256", now, %{"following" => true}, :followed, %{"following" => true}},
        {"%u1.sha256", now + 1_000, %{"following" => false}, :unfollowed,
         %{"following" => false}},
        {"%b1.sha256", now + 2_000, %{"blocking" => true, "following" => false}, :blocked,
         %{"blocking" => true}},
        {"%ub1.sha256", now + 3_000, %{"blocking" => false}, :unblocked, %{"blocking" => false}}
      ]

      rows =
        cases
        |> Enum.map(fn {key, ts, flags, _action, _direction} ->
          msg(
            "@alice",
            key,
            ts,
            Map.merge(%{"type" => "contact", "contact" => "@peer.ed25519"}, flags)
          )
        end)
        |> Timeline.build_feed("@me", %{})

      # The anchor carries no text, so a reply threading under the row
      # draws its direction from here. A block that also retracted the
      # follow still reads "blocked": the block is the relationship the
      # sentence names.
      for {key, _ts, _flags, action, direction} <- cases do
        row = Enum.find(rows, &(&1.msg["key"] == key))
        assert row.contact_action == action
        assert Map.take(row.msg["value"]["content"], ~w(following blocking)) == direction
      end
    end

    test "a contact row bundles a spate; a cooloff opens the next line" do
      then = :timer.hours(24) * 365 * 3

      # a block years ago, then two blocks made in one sitting
      old =
        msg("@alice", "%b1.sha256", 1_000, %{
          "type" => "contact",
          "contact" => "@eve.ed25519",
          "blocking" => true
        })

      first =
        msg("@alice", "%b2.sha256", then, %{
          "type" => "contact",
          "contact" => "@frank.ed25519",
          "blocking" => true
        })

      later =
        msg("@alice", "%b3.sha256", then + :timer.minutes(1), %{
          "type" => "contact",
          "contact" => "@gina.ed25519",
          "blocking" => true
        })

      rows = Timeline.build_feed([old, first, later], "@me", %{})

      # the store-wide drain hands every payload the author's entire
      # contact history; folding all of it into one row reported a
      # lifetime count as a single moment. Each spate keeps its own line
      # instead — newest first, newest edit named first — and the years
      # between the two spates are the break.
      assert Enum.map(rows, &{&1.contact_action, Map.get(&1, &1.contact_action)}) == [
               {:blocked, ["@gina.ed25519", "@frank.ed25519"]},
               {:blocked, ["@eve.ed25519"]}
             ]
    end

    test "a spate chains across the cooloff while the author keeps clicking" do
      then = :timer.hours(24) * 365 * 3
      gap = :timer.minutes(15)

      edits =
        for {key, ts, contact} <- [
              {"%c1.sha256", then, "@dave.ed25519"},
              {"%c2.sha256", then + gap, "@eve.ed25519"},
              {"%c3.sha256", then + gap * 2, "@frank.ed25519"}
            ] do
          msg("@alice", key, ts, %{
            "type" => "contact",
            "contact" => contact,
            "following" => true
          })
        end

      # the spate spans half an hour — longer than the cooloff — but
      # every step is inside it, so the session stays one line
      assert [row] = Timeline.build_feed(edits, "@me", %{})
      assert row.contact_action == :followed
      assert Map.get(row, :followed) == ["@frank.ed25519", "@eve.ed25519", "@dave.ed25519"]
    end

    test "event messages bundle per author and family; a cooloff opens the next line" do
      then = :timer.hours(24) * 365 * 3

      events = [
        msg("@alice", "%e1.sha256", then, %{"type" => "movieclub/new", "title" => "A"}),
        msg("@alice", "%e2.sha256", then + 60_000, %{"type" => "movieclub/new", "title" => "B"}),
        msg("@alice", "%e3.sha256", then + 120_000, %{
          "type" => "movieclub/review",
          "text" => "good"
        }),
        msg("@alice", "%e4.sha256", then + :timer.hours(2), %{
          "type" => "movieclub/new",
          "title" => "C"
        }),
        msg("@alice", "%e5.sha256", then + 150_000, %{
          "type" => "bookclub/new",
          "title" => "D"
        })
      ]

      rows = Timeline.build_feed(events, "@me", %{})

      # Newest first. The two `new` messages and the review made in one
      # sitting are one movieclub line — the sub-type is nothing to a
      # reader who does not implement the protocol — while the bookclub
      # message beside them is another kind and keeps its own row, and
      # the `new` made hours later opens the next movieclub line.
      assert [
               %{msg: %{"key" => "%e4.sha256"}, other_count: 1},
               %{msg: %{"key" => "%e5.sha256"}, other_count: 1},
               %{msg: %{"key" => "%e3.sha256"}, other_count: 3}
             ] = rows
    end

    test "an event spate never swallows an in-window post" do
      then = :timer.hours(24) * 365 * 3

      events = [
        post("@alice", "%p1.sha256", then),
        msg("@alice", "%e1.sha256", then + 1_000, %{"type" => "movieclub/new"}),
        msg("@alice", "%e2.sha256", then + 2_000, %{"type" => "movieclub/new"})
      ]

      rows = Timeline.build_feed(events, "@me", %{})

      # The post keeps its own row (a rootless post heads its own thread);
      # only the unknown run collapses above it.
      assert Enum.map(rows, & &1.kind) == [:other, :thread]
      assert hd(rows).other_count == 2
    end

    test "game messages never become feed rows" do
      then = :timer.hours(24) * 365 * 3
      game_id = String.duplicate("ab", 32)

      events = [
        msg("@alice", "%g1.sha256", then, %{
          "type" => "backgammon/challenge",
          "game_id" => game_id
        }),
        msg("@alice", "%g2.sha256", then + 1_000, %{
          "type" => "backgammon/turn",
          "game_id" => game_id,
          "root" => "%g1.sha256",
          "turn" => 1
        }),
        msg("@alice", "%g3.sha256", then + 1_500, %{
          "type" => "chess/challenge",
          "game_id" => String.duplicate("cd", 32)
        }),
        msg("@alice", "%g4.sha256", then + 1_750, %{
          "type" => "chess/move",
          "game_id" => String.duplicate("cd", 32),
          "root" => "%g3.sha256",
          "ply" => 1
        }),
        msg("@alice", "%g5.sha256", then + 1_800, %{
          "type" => "chess_invite",
          "inviting" => "@bob",
          "myColor" => "white",
          "gameId" => "abcdef"
        }),
        msg("@alice", "%g6.sha256", then + 1_900, %{
          "type" => "chess_move",
          "root" => "%g5.sha256",
          "gameId" => "abcdef",
          "ply" => 1,
          "orig" => "e2",
          "dest" => "e4",
          "fen" => "start"
        }),
        post("@alice", "%p1.sha256", then + 2_000)
      ]

      rows = Timeline.build_feed(events, "@me", %{})

      # A move carries `root` at the challenge, so left in it would thread a
      # board under the invitation; a challenge alone would collapse into a
      # "sent a … message" run. Neither belongs in the social timeline — the
      # gameroom reads them from the store. The chess the network already
      # carries is filed by the same drain in the older format, and is no
      # more a timeline row than this node's own.
      assert Enum.map(rows, & &1.kind) == [:thread]
      assert hd(rows).msg["key"] == "%p1.sha256"
    end
  end

  describe "contacts stream items" do
    defp contacts_state(overrides \\ %{}) do
      Map.merge(
        %{
          client: start_supervised!(FakeClient),
          contacts_ref: :contacts_ref,
          contacts_primed?: false,
          contact_ref: nil,
          contact_buf: [],
          contact_keys: MapSet.new(),
          contact_edges: MapSet.new(),
          collapsed_contacts: %{by_group: %{}, rows: %{}},
          about_ref: nil,
          about_ids: MapSet.new(),
          about_snapshot?: true,
          drain_client: nil,
          last_drain_at: nil,
          follows: [],
          blocked: [],
          self_id: "@me.ed25519",
          status: :connecting,
          acc: [],
          pending: %{},
          reload_timer: nil,
          gen: 0
        },
        overrides
      )
    end

    defp item(graph) do
      {Client, :contacts_ref, {:item, graph}}
    end

    test "first item after connect replaces; later items merge" do
      st = contacts_state()

      {:noreply, st} =
        Timeline.handle_info(item(%{"@a.ed25519" => true, "@b.ed25519" => true}), st)

      assert Enum.sort(st.follows) == ["@a.ed25519", "@b.ed25519", "@me.ed25519"]
      assert st.blocked == []
      assert st.contacts_primed?

      # a live delta — must merge, not replace
      {:noreply, st} = Timeline.handle_info(item(%{"@c.ed25519" => true}), st)
      assert Enum.sort(st.follows) == ["@a.ed25519", "@b.ed25519", "@c.ed25519", "@me.ed25519"]

      # unfollow arrives as null — edge drops, self stays pinned
      {:noreply, st} = Timeline.handle_info(item(%{"@a.ed25519" => nil}), st)
      assert Enum.sort(st.follows) == ["@b.ed25519", "@c.ed25519", "@me.ed25519"]

      # false (block) drops the edge too, and is remembered as a block
      {:noreply, st} = Timeline.handle_info(item(%{"@c.ed25519" => false}), st)
      assert Enum.sort(st.follows) == ["@b.ed25519", "@me.ed25519"]
      assert st.blocked == ["@c.ed25519"]
    end

    test "a block and a follow are independent edges" do
      st = contacts_state()

      # blocking retracts the follow in the same message, so the id is
      # blocked and not followed
      {:noreply, st} =
        Timeline.handle_info(item(%{"@b.ed25519" => false, "@a.ed25519" => true}), st)

      assert Enum.sort(st.follows) == ["@a.ed25519", "@me.ed25519"]
      assert st.blocked == ["@b.ed25519"]

      # unblocking (null) mints no follow back
      {:noreply, st} = Timeline.handle_info(item(%{"@b.ed25519" => nil}), st)
      assert Enum.sort(st.follows) == ["@a.ed25519", "@me.ed25519"]
      assert st.blocked == []

      # and blocking someone we follow takes the follow away
      {:noreply, st} = Timeline.handle_info(item(%{"@a.ed25519" => false}), st)
      assert Enum.sort(st.follows) == ["@me.ed25519"]
      assert st.blocked == ["@a.ed25519"]
    end

    test "self is never blocked" do
      st = contacts_state()

      {:noreply, st} = Timeline.handle_info(item(%{"@me.ed25519" => false}), st)
      assert st.follows == ["@me.ed25519"]
      assert st.blocked == []
    end

    test "self is always pinned, even when the graph mentions it" do
      st = contacts_state()

      {:noreply, st} = Timeline.handle_info(item(%{"@me.ed25519" => true}), st)
      assert st.follows == ["@me.ed25519"]
    end

    test "the first item boots the feed streams; later items schedule reloads" do
      st = contacts_state()

      # first item continues the boot sequence: feeds open, no reload
      {:noreply, st} = Timeline.handle_info(item(%{"@a.ed25519" => true}), st)
      assert st.status == :loading
      assert map_size(st.pending) == 2

      # a delta merges and schedules a prompt reload
      {:noreply, st2} = Timeline.handle_info(item(%{"@a.ed25519" => true}), st)
      assert_received {:reload, 0}
      assert st2.contacts_primed?
    end
  end

  describe "contact drain (messagesByType)" do
    # A broadcast payload has every key a view reads, not just the ones
    # under test: these unit states publish on the real topic, and a
    # half-shaped map would crash any LiveView subscribed at the time.
    defp payload(profiles) do
      %{
        feed: [],
        messages: [],
        like_counts: %{},
        likes_by: %{},
        my_likes: [],
        index: %{},
        follows: [],
        self_id: nil,
        profiles: profiles,
        suggestions: [],
        contacts: [],
        blob_rev: 0
      }
    end

    # Follow events sit outside the per-feed window and never enter the
    # paged publicFeed — the store-wide drain is what keeps them on the
    # timeline at all.
    defp drain_state(overrides) do
      post = msg("@me.ed25519", "%p=.sha256", 5_000, %{"type" => "post", "text" => "hi"})

      follow =
        msg("@a.ed25519", "%c=.sha256", 1_000, %{"type" => "contact", "contact" => "@b=.ed25519"})

      Map.merge(
        %{
          client: start_supervised!(FakeClient),
          contact_ref: :contact_ref,
          contact_buf: [],
          contact_keys: MapSet.new(),
          contact_edges: MapSet.new(),
          collapsed_contacts: %{by_group: %{}, rows: %{}},
          about_ref: nil,
          about_ids: MapSet.new(),
          about_snapshot?: true,
          tombstone_ref: nil,
          tombstone_buf: [],
          tombstone_snapshot?: true,
          edit_ref: nil,
          edit_buf: [],
          edit_snapshot?: true,
          drain_client: nil,
          last_drain_at: nil,
          contacts_ref: nil,
          contacts_primed?: true,
          profile_fetching?: false,
          # @a is a follow id too, so the contact author's profile is
          # never narrowed out of the payload between the two builds.
          follows: ["@me.ed25519", "@a.ed25519"],
          blocked: [],
          self_id: "@me.ed25519",
          status: :loading,
          acc: [post],
          pending: %{},
          abandoned: MapSet.new(),
          messages: payload(%{"@me.ed25519" => %{}, "@a.ed25519" => %{}}),
          blob_rev: 0,
          gen: 0,
          done_count: 0,
          reload_timer: nil,
          active: %{self() => make_ref()}
        },
        Map.new(overrides)
      )
      |> Map.put(:_post, post)
      |> Map.put(:_follow, follow)
    end

    test "a chess sentinel closes the pass instead of being dropped" do
      ref = make_ref()

      st =
        drain_state(%{
          :chess_chess_invite_ref => ref,
          :chess_chess_invite_snapshot? => true
        })

      {:noreply, st} = Timeline.handle_info({Client, ref, {:item, %{"sync" => true}}}, st)

      assert st[:chess_chess_invite_snapshot?] == false
    end

    test "a finished chess walk is followed by a live tail" do
      ref = make_ref()
      main = start_supervised!(%{id: :tail_main, start: {FakeClient, :start_link, [nil]}})
      dedicated = start_supervised!(%{id: :tail_drain, start: {FakeClient, :start_link, [nil]}})

      st =
        drain_state(%{
          :chess_chess_invite_ref => ref,
          :chess_chess_invite_snapshot? => true,
          client: main,
          drain_client: dedicated
        })

      # The walk ends: the source keeps reading through a tail of its own,
      # which is what carries anything published after the backlog.
      {:noreply, st} = Timeline.handle_info({Client, ref, :done}, st)

      assert st[:chess_chess_invite_ref] != nil
      assert st[:chess_chess_invite_snapshot?] == false

      assert FakeClient.streams(dedicated) == [
               {["messagesByType"], [%{"type" => "chess_invite", "live" => true}]}
             ]
    end

    test "both chess formats are buffered under the drain that carried them" do
      invite_ref = make_ref()
      move_ref = make_ref()

      invite =
        msg("@a.ed25519", "%ch1.sha256", 6_000, %{
          "type" => "chess_invite",
          "inviting" => "@b.ed25519",
          "myColor" => "white"
        })

      move =
        msg("@a.ed25519", "%ch2.sha256", 6_100, %{
          "type" => "ssb_chess_move",
          "root" => "%ch1.sha256",
          "ply" => 1,
          "orig" => "e2",
          "dest" => "e4",
          "pgnMove" => "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1",
          "fen" => "e4"
        })

      st =
        drain_state(%{
          :chess_chess_invite_ref => invite_ref,
          :chess_chess_invite_snapshot? => true,
          :chess_ssb_chess_move_ref => move_ref,
          :chess_ssb_chess_move_snapshot? => true
        })

      {:noreply, st} = Timeline.handle_info({Client, invite_ref, {:item, invite}}, st)
      {:noreply, st} = Timeline.handle_info({Client, move_ref, {:item, move}}, st)

      assert st[:chess_chess_invite_buf] == [invite]
      assert st[:chess_ssb_chess_move_buf] == [move]
    end

    test "a stream failure stops the client it abandons" do
      # The client is only ever replaced, never stopped, on a reconnect:
      # a live one keeps its socket and streams into refs this process
      # has dropped. The contacts stream ending mid-session takes that
      # path, so the abandoned client must be closed on the way out.
      client =
        start_supervised!(%{id: :abandoned_client, start: {FakeClient, :start_link, [nil]}})

      st =
        drain_state(
          client: client,
          contacts_ref: :cref,
          contacts_primed?: true,
          blob_ls_ref: nil
        )

      {:noreply, st} = Timeline.handle_info({Client, :cref, {:error, :closed}}, st)

      refute Process.alive?(client)
      assert st.client == nil
      assert st.status == :connecting
    end

    test "a dropped connection says so once, not once per stream" do
      st =
        drain_state(
          status: :ok,
          pending: %{1 => "@a.ed25519", 2 => "@b.ed25519", 3 => "@c.ed25519"}
        )

      log =
        capture_debug(fn ->
          {:noreply, st} = Timeline.handle_info({Client, 1, {:error, :closed}}, st)
          {:noreply, st} = Timeline.handle_info({Client, 2, {:error, :closed}}, st)
          {:noreply, _st} = Timeline.handle_info({Client, 3, {:error, :closed}}, st)
        end)

      # Three streams on one socket close: one line, not three.
      assert length(Regex.scan(~r/timeline: feed connection closed/, log)) == 1
    end

    test "a drain landing after the feed payload rebuilds with follow rows, window intact" do
      st = drain_state(pending: %{123 => "@me.ed25519"})

      # the feed window finishes first: payload is final, no contacts yet
      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)
      assert st.status == :ok
      assert Enum.any?(st.messages.feed, &(&1.msg["key"] == "%p=.sha256"))
      refute Enum.any?(st.messages.feed, &(&1.kind == :contact))

      # The head the fold resolved rides with each message, so the tab can
      # place a message in its row without walking a chain it may not hold.
      # The stamp rides too: this copy is what a thread on the post page
      # ages by.
      assert %{"root_key" => "%p=.sha256", "value" => %{"timestamp" => 5_000}} =
               Enum.find(st.messages.messages, &(&1["key"] == "%p=.sha256"))

      # then the drain lands
      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, st._follow}}, st)
      assert st.contact_buf == [st._follow]
      refute MapSet.member?(st.contact_keys, st._follow["key"])

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)
      assert st.contact_ref == nil
      assert MapSet.member?(st.contact_keys, st._follow["key"])

      # the rebuild carries follow rows AND the window it already had
      assert Enum.any?(st.messages.feed, &(&1.kind == :contact))
      assert Enum.any?(st.messages.feed, &(&1.msg["key"] == "%p=.sha256"))
    end

    test "contact rows from accounts this one does not follow stay out" do
      st = drain_state(pending: %{123 => "@me.ed25519"})
      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)

      stranger =
        msg("@stranger.ed25519", "%s=.sha256", 2_000, %{
          "type" => "contact",
          "contact" => "@x=.ed25519",
          "following" => true
        })

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, st._follow}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, stranger}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)

      # The drain reads the whole store, but a timeline shows the people
      # its reader follows: a stranger's follow spates would otherwise
      # fill the row cap and push the reader's own feed off the bottom.
      authors =
        for %{kind: :contact, msg: %{"value" => %{"author" => author}}} <- st.messages.feed,
            do: author

      assert authors == ["@a.ed25519"]
    end

    test "a drain finishing mid-stream merges quietly; the feed's own finalize carries it" do
      st = drain_state(status: :ok, pending: %{123 => "@me.ed25519"})

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, st._follow}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)

      # merged, but no rebuild while the feed window is still streaming
      assert MapSet.member?(st.contact_keys, st._follow["key"])
      assert st.messages.feed == []

      # the feed's finalize pass picks the drain up
      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)
      assert Enum.any?(st.messages.feed, &(&1.kind == :contact))
      assert Enum.any?(st.messages.feed, &(&1.msg["key"] == "%p=.sha256"))
    end

    test "a repeat of an already-known contact neither accumulates nor rebroadcasts" do
      st_follow =
        msg("@a.ed25519", "%c=.sha256", 1_000, %{
          "type" => "contact",
          "contact" => "@b=.ed25519",
          "following" => true
        })

      edges = MapSet.new([{"@a.ed25519", "@b=.ed25519"}])

      st =
        drain_state(
          status: :ok,
          pending: %{},
          contact_keys: MapSet.new([st_follow["key"]]),
          contact_edges: edges,
          messages: %{feed: [:untouched], profiles: %{}}
        )

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, st_follow}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)

      assert st.contact_keys == MapSet.new([st_follow["key"]])
      assert st.contact_edges == edges
      assert st.messages.feed == [:untouched]
    end

    # A spate outlives the messages that formed it. The fold keeps the
    # row and the bounds of the edits behind it, not a copy of every
    # contact edit the node holds — so these cover the merge that used to
    # be a re-read of the direction's whole history.
    # Each pass is a fresh connection: the drain closes when it ends and
    # the next reload opens another.
    defp drain_contacts(st, msgs) do
      st = %{st | contact_ref: :contact_ref}

      Enum.reduce(msgs, st, fn m, st ->
        {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, m}}, st)
        st
      end)
      |> then(fn st ->
        {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)
        st
      end)
    end

    defp followed_row(st, author \\ "@me.ed25519"),
      do: st.collapsed_contacts.rows[{author, :followed}]

    defp follow(author, key, ts, contact) do
      msg(author, key, ts, %{"type" => "contact", "contact" => contact, "following" => true})
    end

    test "a later drain joins the spate it belongs to" do
      st =
        drain_contacts(drain_state(status: :ok, pending: %{}), [
          follow("@me.ed25519", "%k1.sha256", 10_000, "@b=.ed25519")
        ])

      assert [%{contacts: ["@b=.ed25519"], anchor_ts: 10_000}] = followed_row(st)

      st =
        drain_contacts(st, [follow("@me.ed25519", "%k2.sha256", 70_000, "@c=.ed25519")])

      # one line, newest edit named first: the same row a single fold
      # over both messages produces
      assert [%{contacts: ["@c=.ed25519", "@b=.ed25519"], anchor_ts: 70_000}] = followed_row(st)
    end

    test "an edit landing in the gap joins the line above it, not the one below" do
      st =
        drain_contacts(drain_state(status: :ok, pending: %{}), [
          follow("@me.ed25519", "%g1.sha256", 10_000, "@b=.ed25519"),
          follow("@me.ed25519", "%g2.sha256", 10_000 + :timer.minutes(30), "@c=.ed25519")
        ])

      # half an hour apart is past the cooloff, so the drain reads as
      # two sittings
      assert [_, _] = followed_row(st)

      st =
        drain_contacts(st, [
          follow("@me.ed25519", "%g3.sha256", 10_000 + :timer.minutes(25), "@d=.ed25519")
        ])

      # A spate is measured from its newest edit, so this one is inside
      # the newer sitting and years clear of the older one: one line, in
      # the same place a single fold over all three would put it.
      assert [%{contacts: ["@c=.ed25519", "@d=.ed25519"]}, %{contacts: ["@b=.ed25519"]}] =
               followed_row(st)
    end

    test "an edit past the cooloff opens a row of its own" do
      st =
        drain_contacts(drain_state(status: :ok, pending: %{}), [
          follow("@me.ed25519", "%o1.sha256", 10_000, "@b=.ed25519")
        ])

      st =
        drain_contacts(st, [follow("@me.ed25519", "%o2.sha256", 10_000_000, "@c=.ed25519")])

      assert [%{contacts: ["@c=.ed25519"]}, %{contacts: ["@b=.ed25519"]}] = followed_row(st)
    end

    test "directions stay apart: a later follow never joins a block" do
      st =
        drain_contacts(drain_state(status: :ok, pending: %{}), [
          msg("@me.ed25519", "%d1.sha256", 10_000, %{
            "type" => "contact",
            "contact" => "@b=.ed25519",
            "blocking" => true
          })
        ])

      st =
        drain_contacts(st, [follow("@me.ed25519", "%d2.sha256", 10_500, "@c=.ed25519")])

      assert [%{contacts: ["@b=.ed25519"]}] =
               st.collapsed_contacts.rows[{"@me.ed25519", :blocked}]

      assert [%{contacts: ["@c=.ed25519"]}] = followed_row(st)
    end

    test "a stream error drops the buffer and keeps what already merged" do
      st = drain_state(contact_keys: MapSet.new(["kept"]), contact_buf: ["partial"])

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:error, :closed}}, st)
      assert st.contact_ref == nil
      assert st.contact_buf == []
      assert st.contact_keys == MapSet.new(["kept"])
    end

    test "a reload opens the drain alongside the feed window" do
      st = drain_state(contact_ref: nil, status: :ok)

      {:noreply, st} = Timeline.handle_info({:reload, 0}, st)
      assert is_reference(st.contact_ref)
      # The about pass opens on the same reload, in its own slot.
      assert is_reference(st.about_ref)
      # So do the tombstone and edit passes.
      assert is_reference(st.tombstone_ref)
      assert is_reference(st.edit_ref)
      assert map_size(st.pending) >= 1
      assert st.acc == []
    end

    test "the about drain resumes from its cursor" do
      MessageIndex.clear_cursor("about")
      MessageIndex.advance_cursor("about", 42)

      dedicated =
        start_supervised!(%{id: :fake_about_drain, start: {FakeClient, :start_link, [nil]}})

      st = drain_state(about_ref: nil, status: :ok, drain_client: dedicated)
      {:noreply, _st} = Timeline.handle_info({:reload, 0}, st)

      assert {["messagesByType"],
              [%{"type" => "about", "live" => true, "old" => true, "gt" => 42}]} in FakeClient.streams(
               dedicated
             )
    end

    test "an about item is written through and moves the about cursor" do
      MessageIndex.clear_cursor("about")
      ref = make_ref()

      about =
        msg("@a.ed25519", "%about10.sha256", 7_000, %{
          "type" => "about",
          "about" => "@b.ed25519",
          "name" => "B"
        })
        # The envelope's own received time is what the cursor compares.
        |> Map.put("timestamp", 7_000)

      # A third party's word about B: the id joins the rail's filter, the
      # name is not B's own and is not written.
      st =
        drain_state(about_ref: ref, about_snapshot?: false, status: :loading)

      {:noreply, st} = Timeline.handle_info({Client, ref, {:item, about}}, st)

      assert MapSet.member?(st.about_ids, "@b.ed25519")
      assert MapSet.member?(Profile.about_ids(), "@b.ed25519")
      assert MessageIndex.cursor("about") == 7_000
    end

    test "the drain opens on its dedicated connection, never the shared one" do
      main = start_supervised!(%{id: :fake_main, start: {FakeClient, :start_link, [nil]}})

      dedicated =
        start_supervised!(%{id: :fake_dedicated, start: {FakeClient, :start_link, [nil]}})

      st = drain_state(contact_ref: nil, status: :ok, client: main, drain_client: dedicated)

      # No cursor from an earlier case: this asserts the first pass of a
      # store the drains have never read.
      MessageIndex.clear_cursor("contact")
      MessageIndex.clear_cursor("about")

      {:noreply, st} = Timeline.handle_info({:reload, 0}, st)

      assert is_reference(st.contact_ref)
      assert st.drain_client == dedicated

      assert FakeClient.streams(dedicated) == [
               {["messagesByType"], [%{"type" => "contact", "old" => true}]},
               {["messagesByType"], [%{"type" => "about", "live" => true, "old" => true}]},
               {["messagesByType"], [%{"type" => "delete", "live" => true, "old" => true}]},
               {["messagesByType"], [%{"type" => "post-edit", "live" => true, "old" => true}]},
               {["messagesByType"], [%{"type" => "backgammon/*", "live" => true, "old" => true}]},
               # The chess walks are plain requests: asking for the backlog
               # and the live tail together lost the backlog, so the tail
               # opens only once a walk has ended. This node's own namespace
               # is asked for by name — the engine has no `chess/*` wildcard.
               {["messagesByType"], [%{"type" => "chess/challenge"}]},
               {["messagesByType"], [%{"type" => "chess/accept"}]},
               {["messagesByType"], [%{"type" => "chess/move"}]},
               {["messagesByType"], [%{"type" => "chess/resign"}]},
               {["messagesByType"], [%{"type" => "chess/withdraw"}]},
               {["messagesByType"], [%{"type" => "chess_invite"}]},
               {["messagesByType"], [%{"type" => "chess_invite_accept"}]},
               {["messagesByType"], [%{"type" => "chess_move"}]},
               {["messagesByType"], [%{"type" => "chess_game_end"}]},
               {["messagesByType"], [%{"type" => "ssb_chess_invite"}]},
               {["messagesByType"], [%{"type" => "ssb_chess_invite_accept"}]},
               {["messagesByType"], [%{"type" => "ssb_chess_move"}]},
               {["messagesByType"], [%{"type" => "ssb_chess_game_end"}]}
             ]

      # Every name this node publishes is asked for by name, so a game played
      # here reaches the room the same way a network game does.
      assert Enum.map(Game.names(), &("chess/" <> &1)) ==
               ~w(chess/challenge chess/accept chess/move chess/resign chess/withdraw)

      # the shared connection carries only the per-feed windows
      assert FakeClient.streams(main) != []

      assert Enum.all?(FakeClient.streams(main), fn {name, _args} ->
               name != ["messagesByType"]
             end)
    end

    test "a completed drain is not re-opened on the next reload" do
      st =
        drain_state(
          contact_ref: nil,
          status: :ok,
          last_drain_at: System.monotonic_time(:millisecond)
        )

      {:noreply, st} = Timeline.handle_info({:reload, 0}, st)
      # The contact drain waits out its refresh window…
      assert st.contact_ref == nil
      # …while the about tail is live: once open it stays open, and a
      # closed one reopens on the next heartbeat regardless of the window.
      assert is_reference(st.about_ref)
    end

    test "the drain re-opens once the refresh window has passed" do
      stale = System.monotonic_time(:millisecond) - 16 * 60_000
      st = drain_state(contact_ref: nil, status: :ok, last_drain_at: stale)

      {:noreply, st} = Timeline.handle_info({:reload, 0}, st)
      assert is_reference(st.contact_ref)
    end

    test "a long pass folds in batches instead of holding every message" do
      st = drain_state([])

      msgs =
        for i <- 1..501 do
          msg("@a.ed25519", "%b#{i}=.sha256", 1_000 + i, %{
            "type" => "contact",
            "contact" => "@b#{i}=.ed25519",
            "following" => true
          })
        end

      st =
        Enum.reduce(msgs, st, fn m, st ->
          {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:item, m}}, st)
          st
        end)

      # A full batch merges as it fills; what is left is only the tail
      # that has not reached the batch size yet.
      assert length(st.contact_buf) < 500
      assert MapSet.size(st.contact_edges) == 500

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)
      assert st.contact_buf == []
      assert MapSet.size(st.contact_edges) == 501
    end

    test "a completed pass stamps the refresh window" do
      st = drain_state(status: :ok, pending: %{})

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, :done}, st)
      assert is_integer(st.last_drain_at)
    end

    test "a stream error drops the buffer, keeps what merged, and rotates the connection" do
      dedicated =
        start_supervised!(%{id: :fake_error_client, start: {FakeClient, :start_link, [nil]}})

      st =
        drain_state(
          contact_keys: MapSet.new(["kept"]),
          contact_buf: ["partial"],
          drain_client: dedicated
        )

      {:noreply, st} = Timeline.handle_info({Client, :contact_ref, {:error, :closed}}, st)
      assert st.contact_ref == nil
      assert st.contact_buf == []
      assert st.contact_keys == MapSet.new(["kept"])
      assert st.drain_client == nil
    end

    test "drain connection death clears the dangling refs" do
      st =
        drain_state(
          contact_ref: :contact_ref,
          contact_buf: ["partial"],
          about_ref: :about_ref,
          drain_client: self()
        )

      {:noreply, st} = Timeline.handle_info({:EXIT, self(), :closed}, st)
      assert st.drain_client == nil
      assert st.contact_ref == nil
      assert st.contact_buf == []
      assert st.about_ref == nil
    end

    test "the about pass folds feed targets and completes into the filter" do
      st = drain_state(about_ref: :about_ref, status: :ok)
      target = "@b-about-#{:erlang.unique_integer([:positive])}=.ed25519"

      # The target names itself.
      about =
        msg(target, "%a=.sha256", 9_000, %{
          "type" => "about",
          "about" => target,
          "name" => "Mayor",
          "description" => "nasty, brutish, short"
        })

      # Abouts that target a message, or of another type, name no feed.
      other =
        msg("@c=.ed25519", "%d=.sha256", 9_000, %{"type" => "about", "about" => "%m=.sha256"})

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, about}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, other}}, st)

      assert st.about_ids == MapSet.new([target])

      # The name and bio ride the same drain into the read model, so the
      # profile page reads them from ETS instead of a sidecar round-trip.
      assert Profile.get(target) == %{
               name: "Mayor",
               image: nil,
               description: "nasty, brutish, short"
             }

      # The contact pass is untouched while the about pass runs.
      assert st.contact_ref == :contact_ref

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, :done}, st)

      assert st.about_ref == nil
      assert st.about_ids == MapSet.new([target])
    end

    test "an about names a feed only from the feed itself or from us" do
      st = drain_state(about_ref: :about_ref, status: :ok)

      stranger = "@stranger-#{:erlang.unique_integer([:positive])}=.ed25519"
      ours = "@ours-#{:erlang.unique_integer([:positive])}=.ed25519"
      labelled = "@labelled-#{:erlang.unique_integer([:positive])}=.ed25519"

      # We name a feed we follow.
      from_us =
        msg("@me.ed25519", "%us=.sha256", 9_000, %{
          "type" => "about",
          "about" => ours,
          "name" => "Our name for them"
        })

      # A third party names a feed. Anyone can publish one of these, so it
      # is a fact about the id but not a name the feed wears.
      from_third_party =
        msg(stranger, "%them=.sha256", 9_000, %{
          "type" => "about",
          "about" => labelled,
          "name" => "Someone else's label",
          "description" => "not their bio"
        })

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_us}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_third_party}}, st)

      assert Profile.get(ours) == %{name: "Our name for them", image: nil, description: nil}
      assert Profile.get(labelled) == nil

      # Both ids are still feeds the store can speak for.
      assert st.about_ids == MapSet.new([ours, labelled])
    end

    test "an about's picture lands only from the feed itself or from us" do
      st = drain_state(about_ref: :about_ref, status: :ok)

      own = "@b-img-own-#{:erlang.unique_integer([:positive])}=.ed25519"
      ours = "@b-img-ours-#{:erlang.unique_integer([:positive])}=.ed25519"
      labelled = "@b-img-labelled-#{:erlang.unique_integer([:positive])}=.ed25519"

      # The feed sets its own picture.
      from_them =
        msg(own, "%them=.sha256", 9_000, %{
          "type" => "about",
          "about" => own,
          "image" => %{"link" => "&own=.sha256"}
        })

      # We set an alias picture for a feed we follow.
      from_us =
        msg("@me.ed25519", "%us=.sha256", 9_000, %{
          "type" => "about",
          "about" => ours,
          "image" => "&ours=.sha256"
        })

      # A third party's picture for a feed is not the feed's picture.
      from_third_party =
        msg("@stranger.ed25519", "%them=.sha256", 9_000, %{
          "type" => "about",
          "about" => labelled,
          "image" => "&someone-elses=.sha256"
        })

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_them}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_us}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_third_party}}, st)

      assert Profile.image(own) == "&own=.sha256"
      assert Profile.image(ours) == "&ours=.sha256"
      assert Profile.get(labelled) == nil

      # All three are still feeds the store can speak for.
      assert st.about_ids == MapSet.new([own, ours, labelled])
    end

    test "our alias stands over the feed's own later name, and can be taken back" do
      st = drain_state(about_ref: :about_ref, status: :ok)
      target = "@b-pin-#{:erlang.unique_integer([:positive])}=.ed25519"

      # The feed names itself first…
      from_them =
        msg(target, "%them=.sha256", 9_000, %{
          "type" => "about",
          "about" => target,
          "name" => "Their word"
        })

      # …then we alias it. Ours is ours: it stands over the feed's own
      # name, whatever order the messages came in.
      from_us =
        msg("@me.ed25519", "%us=.sha256", 9_500, %{
          "type" => "about",
          "about" => target,
          "name" => "Our alias"
        })

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_them}}, st)
      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, from_us}}, st)

      assert Profile.display_name(target) == "Our alias"

      # An emptied name from us is the take-back: the feed's own word,
      # kept in its own slot all along, stands again.
      clear =
        msg("@me.ed25519", "%us2=.sha256", 10_000, %{
          "type" => "about",
          "about" => target,
          "name" => ""
        })

      {:noreply, _st} = Timeline.handle_info({Client, :about_ref, {:item, clear}}, st)

      assert Profile.display_name(target) == "Their word"
    end

    test "a completed about pass marks an empty store" do
      # An empty pass must read as "no abouts in the store" — nil means
      # "not read yet" and would keep the filter off forever.
      st = drain_state(about_ref: :about_ref, status: :ok)
      {:noreply, st} = Timeline.handle_info({Client, :about_ref, :done}, st)
      assert st.about_ids == MapSet.new()
    end

    test "a live about republishes the payload with the name it taught" do
      target = "@b-live-#{:erlang.unique_integer([:positive])}=.ed25519"
      :ok = Phoenix.PubSub.subscribe(HighWire.PubSub, Timeline.topic())

      st =
        drain_state(
          about_ref: :about_ref,
          about_snapshot?: false,
          status: :ok,
          messages: payload(%{target => %{name: nil, image: nil}})
        )

      about =
        msg(target, "%a=.sha256", 9_000, %{
          "type" => "about",
          "about" => target,
          "name" => "Live Name"
        })

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:item, about}}, st)

      assert Profile.display_name(target) == "Live Name"
      assert st.messages.profiles[target] == %{name: "Live Name", image: nil}

      assert_receive {Timeline, :updated, %{profiles: %{^target => %{name: "Live Name"}}}}
    end

    test "fetched profiles keep the engine's image and take the trusted name" do
      id = "@b-fetched-#{:erlang.unique_integer([:positive])}=.ed25519"
      :ok = Profile.put_about(id, %{"name" => "Trusted"})

      st =
        drain_state(
          status: :ok,
          messages: payload(%{id => %{name: nil, image: "&old=.sha256"}})
        )

      fetched = %{id => %{name: "Some Third Party", image: "&new=.sha256"}}
      {:noreply, st} = Timeline.handle_info({:profiles_fetched, fetched}, st)

      assert st.messages.profiles[id] == %{name: "Trusted", image: "&new=.sha256"}
      assert Profile.get(id) == %{name: "Trusted", image: "&new=.sha256", description: nil}
    end

    test "the first payload takes cached names from disk before the engine answers" do
      id = "@b-disk-#{:erlang.unique_integer([:positive])}=.ed25519"
      :ok = Profile.put_about(id, %{"name" => "From disk"})
      post = msg(id, "%disk=.sha256", 9_000, %{"type" => "post", "text" => "hello"})

      st =
        drain_state(
          acc: [post],
          pending: %{123 => "@me.ed25519"},
          messages: payload(%{})
        )

      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)

      assert st.messages.profiles[id] == %{name: "From disk", image: nil}
    end

    test "an engine answer with no picture clears the cached one" do
      id = "@b-disk-img-#{:erlang.unique_integer([:positive])}=.ed25519"
      :ok = Profile.put_about(id, %{"name" => "From disk"})
      Profile.put_all(%{id => %{image: "&cached=.sha256"}})
      post = msg(id, "%disk-img=.sha256", 9_000, %{"type" => "post", "text" => "hello"})

      st =
        drain_state(
          acc: [post],
          pending: %{123 => "@me.ed25519"},
          messages: payload(%{id => %{name: nil, image: nil}})
        )

      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)

      assert st.messages.profiles[id] == %{name: "From disk", image: nil}
    end

    test "a failed about pass keeps whatever arrived" do
      st = drain_state(about_ref: :about_ref, about_ids: MapSet.new(["@b=.ed25519"]))

      {:noreply, st} = Timeline.handle_info({Client, :about_ref, {:error, :closed}}, st)

      assert st.about_ref == nil
      assert st.about_ids == MapSet.new(["@b=.ed25519"])
    end
  end

  # patchwork.publicFeed.latest is the engine's append push: a live tail
  # that carries each new thread event the moment it is ingested. It is
  # what lets the reload heartbeat stay long — a peer's post arrives here
  # rather than on the next full window re-fetch.
  describe "append tail (patchwork.publicFeed.latest)" do
    # A latest item is the full {key, value, timestamp} message plus
    # rootId (and, for a reply, the root object) — a superset of a window
    # row. The extra fields are ignored by the builders; only the author
    # and content matter here.
    defp latest_item(author, key, timestamp, content) do
      Map.put(msg(author, key, timestamp, content), "rootId", key)
    end

    test "a followed feed's post joins the window and rebuilds when idle" do
      st = drain_state(status: :ok, pending: %{}, latest_ref: :latest_ref)

      post = latest_item("@a.ed25519", "%new=.sha256", 9_000, %{"type" => "post", "text" => "yo"})
      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, {:item, post}}, st)

      # the tail stays open
      assert st.latest_ref == :latest_ref
      # the item joined the window…
      assert Enum.any?(st.acc, &(&1["key"] == "%new=.sha256"))
      # …and an idle timeline rebuilt so the row is on screen now
      assert Enum.any?(st.messages.feed, &(&1.msg["key"] == "%new=.sha256"))
    end

    test "a post by an account this one does not follow is dropped" do
      st = drain_state(status: :ok, pending: %{}, latest_ref: :latest_ref)

      stranger =
        latest_item("@stranger.ed25519", "%stranger=.sha256", 9_000, %{
          "type" => "post",
          "text" => "not for you"
        })

      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, {:item, stranger}}, st)

      # the tail is store-wide; the window is follows-only, so the item
      # never joins and no rebuild happens
      refute Enum.any?(st.acc, &(&1["key"] == "%stranger=.sha256"))
      assert st.messages.feed == []
    end

    test "a landing post merges quietly while the window is still streaming" do
      st = drain_state(status: :ok, pending: %{123 => "@me.ed25519"}, latest_ref: :latest_ref)

      post =
        latest_item("@a.ed25519", "%early=.sha256", 9_000, %{"type" => "post", "text" => "hi"})

      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, {:item, post}}, st)

      # merged into the window, but no rebuild while feeds are in flight
      assert Enum.any?(st.acc, &(&1["key"] == "%early=.sha256"))
      assert st.messages.feed == []

      # the window's own finalize carries the merged post
      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)
      assert Enum.any?(st.messages.feed, &(&1.msg["key"] == "%early=.sha256"))
    end

    test "a dropped tail clears its ref and arms its own reopen" do
      st = drain_state(latest_ref: :latest_ref)

      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, {:error, :closed}}, st)

      # not waiting on the heartbeat: the reopen is armed already
      assert st.latest_ref == nil
      assert is_reference(st.latest_retry_timer)
    end

    test "an ended tail arms a reopen too" do
      st = drain_state(latest_ref: :latest_ref)

      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, :done}, st)

      assert st.latest_ref == nil
      assert is_reference(st.latest_retry_timer)
    end

    test "the armed reopen opens the tail without waiting for a heartbeat" do
      st = drain_state(status: :ok, latest_ref: nil)

      {:noreply, st} = Timeline.handle_info({:reopen_latest, 0, 1}, st)

      assert is_reference(st.latest_ref)
      # opened, so nothing is left pending
      assert st.latest_retry_timer == nil
    end

    test "a reopen for a stale generation does nothing" do
      # a viewer left and activate/1 re-armed the world under a new gen
      st = drain_state(latest_ref: nil, gen: 3)

      {:noreply, st} = Timeline.handle_info({:reopen_latest, 2, 1}, st)

      assert st.latest_ref == nil
    end

    test "each failed reopen backs the next attempt off, capped" do
      # a nil client fails every reopen, so each attempt arms the next
      st = drain_state(client: nil, latest_ref: :latest_ref)

      # the drop itself: one second, not a heartbeat
      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, {:error, :closed}}, st)
      assert retry_left(st) in 950..1_000

      {:noreply, st} = Timeline.handle_info({:reopen_latest, 0, 1}, st)
      assert retry_left(st) in 1_950..2_000

      # and it holds however many failures pile up
      {:noreply, st} = Timeline.handle_info({:reopen_latest, 0, 40}, st)
      assert retry_left(st) in 29_950..30_000
    end

    # Read the armed delay, then clear it so the test leaves no timer
    # behind in its own mailbox.
    defp retry_left(st) do
      left = Process.read_timer(st.latest_retry_timer)
      Process.cancel_timer(st.latest_retry_timer)
      left
    end

    test "a reload that reopens the tail cancels its pending reopen" do
      # otherwise the stale timer would still be armed on the next drop,
      # and schedule_latest_retry/2 would decline to arm a second one
      st = drain_state(contact_ref: nil, status: :ok, latest_ref: nil)
      st = Map.put(st, :latest_retry_timer, Process.send_after(self(), :never, 60_000))

      {:noreply, st} = Timeline.handle_info({:reload, 0}, st)

      assert is_reference(st.latest_ref)
      assert st.latest_retry_timer == nil
    end

    test "a reload opens the tail alongside the window when none is open" do
      st = drain_state(contact_ref: nil, status: :ok, latest_ref: nil)

      {:noreply, st} = Timeline.handle_info({:reload, 0}, st)
      assert is_reference(st.latest_ref)
    end
  end

  # A reply can reach the window without the post it answers: the per-feed
  # streams carry recent history only. The row then says the post is not
  # shown and the tab draws the reply beside the loaded thread. The fold
  # fetches the missing chain in, so the reply seats under the post it
  # answers and appears exactly once.
  describe "a reply whose post aged out of the window" do
    defmodule BodyClient do
      @moduledoc false
      use GenServer

      def start_link(bodies), do: GenServer.start_link(__MODULE__, bodies)

      def calls(client), do: GenServer.call(client, :calls)

      @impl true
      def init(bodies), do: {:ok, {bodies, []}}

      @impl true
      def handle_call({:call, ["get"], [%{"id" => key}]}, _from, {bodies, calls}) do
        reply =
          case Map.fetch(bodies, key) do
            {:ok, value} -> {:ok, value}
            :error -> {:ok, %{"message" => "message not found", "name" => "Error"}}
          end

        {:reply, reply, {bodies, [{key, reply} | calls]}}
      end

      def handle_call({:call, name, _args}, _from, {bodies, calls}) do
        {:reply, {:ok, nil}, {bodies, [{name, nil} | calls]}}
      end

      def handle_call(:calls, _from, {_bodies, calls} = state) do
        {:reply, Enum.reverse(calls), state}
      end
    end

    defp reply_to(root, key, ts) do
      msg("@a.ed25519", key, ts, %{
        "type" => "post",
        "text" => "answering",
        "root" => root,
        "branch" => root
      })
    end

    defp head_post(key, text) do
      msg("@a.ed25519", key, 1_000, %{"type" => "post", "text" => text})
    end

    defp gets(client), do: BodyClient.calls(client)

    defp finalize_with(st, item) do
      {:noreply, st} = Timeline.handle_info({Client, :latest_ref, {:item, item}}, st)
      st
    end

    test "is fetched into the window and heads its row, with the reply once" do
      head = head_post("%head=.sha256", "the original")
      client = start_supervised!({BodyClient, %{"%head=.sha256" => head["value"]}})
      reply = reply_to("%head=.sha256", "%reply=.sha256", 9_000)

      st =
        drain_state(status: :ok, pending: %{}, latest_ref: :latest_ref, acc: [], client: client)

      st = finalize_with(st, reply)

      # one row for the conversation, headed by the post that was missing
      assert [row] = st.messages.feed
      assert row.kind == :thread
      assert row.rooted?
      assert row.root_key == "%head=.sha256"
      assert row.msg["key"] == "%head=.sha256"
      assert row.msg["value"]["content"]["text"] == "the original"

      # the reply is a preview of that row, and only once
      assert row.replies == 1
      assert Enum.map(row.recent, & &1["key"]) == ["%reply=.sha256"]

      # the body was asked for once and kept for later reloads
      assert Enum.count(gets(client), &match?({key, _} when key == "%head=.sha256", &1)) == 1
      assert st.adopted["%head=.sha256"]["key"] == "%head=.sha256"
    end

    test "is not re-asked after the store says it does not hold it" do
      client = start_supervised!({BodyClient, %{}})
      reply = reply_to("%gone=.sha256", "%reply=.sha256", 9_000)

      st =
        drain_state(status: :ok, pending: %{}, latest_ref: :latest_ref, acc: [], client: client)

      st = finalize_with(st, reply)

      # nothing to adopt: the reply still heads its own row and says so
      assert [row] = st.messages.feed
      refute row.rooted?
      assert row.root_key == "%gone=.sha256"
      assert MapSet.member?(st.adopt_tried, "%gone=.sha256")

      # a later finalize does not ask again
      st = finalize_with(st, head_post("%other=.sha256", "another post"))

      assert Enum.count(gets(client), &match?({key, _} when key == "%gone=.sha256", &1)) == 1
      assert Enum.any?(st.messages.feed, &(&1.msg["key"] == "%other=.sha256"))
    end

    test "a body already adopted rides a fresh window without another get" do
      head = head_post("%head=.sha256", "the original")
      client = start_supervised!({BodyClient, %{"%head=.sha256" => head["value"]}})
      reply = reply_to("%head=.sha256", "%reply=.sha256", 9_000)

      st =
        drain_state(
          status: :ok,
          pending: %{},
          latest_ref: :latest_ref,
          acc: [reply],
          adopted: %{"%head=.sha256" => head},
          client: client
        )

      st = finalize_with(st, head_post("%other=.sha256", "another post"))

      row = Enum.find(st.messages.feed, &(&1.kind == :thread))
      assert row.rooted?
      assert row.msg["key"] == "%head=.sha256"
      refute Enum.any?(gets(client), &match?({key, _} when key == "%head=.sha256", &1))
    end
  end

  describe "blob wants" do
    # A body embedding an image the store has never seen, with every
    # profile already known — the finalize shape where the worker used
    # to be skipped on an empty missing list, taking every blob want
    # with it. Fresh posts by known authors are the common case.
    test "ride even when every profile is already known" do
      client = start_supervised!(%{id: :blob_client, start: {FakeClient, :start_link, [nil]}})
      img = "&" <> String.duplicate("A", 43) <> "=.sha256"

      post =
        msg("@me.ed25519", "%p=.sha256", 5_000, %{"type" => "post", "text" => "![x](#{img})"})

      st = drain_state(pending: %{123 => "@me.ed25519"}, acc: [post], client: client)

      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)

      assert st.profile_fetching?
      assert_receive {:profiles_fetched, _}, 2_000

      # The wants ride behind the publish, so they land on the worker's
      # own schedule rather than ahead of the names it just resolved.
      assert eventual(fn ->
               Enum.any?(FakeClient.calls(client), &match?({["blobs", "want"], [^img]}, &1))
             end)
    end

    test "a linked blob is wanted like an image" do
      client =
        start_supervised!(%{id: :link_blob_client, start: {FakeClient, :start_link, [nil]}})

      ref = Blob.ref("linked")

      post =
        msg("@me.ed25519", "%link=.sha256", 5_000, %{
          "type" => "post",
          "text" => "[the page](#{ref})"
        })

      st = drain_state(pending: %{123 => "@me.ed25519"}, acc: [post], client: client)

      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)

      assert st.profile_fetching?
      assert_receive {:profiles_fetched, _}, 2_000

      assert eventual(fn ->
               Enum.any?(FakeClient.calls(client), &match?({["blobs", "want"], [^ref]}, &1))
             end)
    end

    test "a view asks for its own missing blobs without storing a set" do
      client =
        start_supervised!(%{id: :view_blob_client, start: {FakeClient, :start_link, [nil]}})

      ref = Blob.ref("view-wanted")
      st = drain_state(pending: %{}, acc: [], client: client)

      {:noreply, st2} = Timeline.handle_cast({:want_blobs, [ref]}, st)

      assert st2 == st

      assert eventual(fn ->
               Enum.any?(FakeClient.calls(client), &match?({["blobs", "want"], [^ref]}, &1))
             end)
    end

    test "no worker when nothing is missing and nothing is unseen" do
      st = drain_state(pending: %{123 => "@me.ed25519"})

      {:noreply, st} = Timeline.handle_info({Client, 123, :done}, st)

      refute st.profile_fetching?
      refute_receive {:profiles_fetched, _}, 100
    end
  end

  # Answers Client.call/4-shaped get requests with the shape a missing
  # message actually comes back as: an :ok error map, not a message.
  defmodule GhostClient do
    @moduledoc false
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(_), do: {:ok, nil}

    @impl true
    def handle_call({:call, _name, _args}, _from, state) do
      {:reply, {:ok, %{"message" => "message not found", "name" => "Error", "stack" => "_"}},
       state}
    end

    # The broken thread.sorted answers with an empty stream — no items,
    # no sentinel. The page must fall back to the window either way.
    def handle_call({:stream, _name, _args, _subscriber}, _from, state) do
      {:reply, {:ok, make_ref()}, state}
    end
  end

  # Answers patchwork.thread.sorted by replaying canned items to the
  # subscriber before the stream call even returns — the drain finds
  # them waiting in its mailbox — and serves everything else a
  # method-not-found, so get falls through to the window.
  defmodule ThreadClient do
    @moduledoc false
    use GenServer

    def start(items), do: GenServer.start_link(__MODULE__, items)

    @impl true
    def init(items), do: {:ok, items}

    @impl true
    def handle_call({:stream, name, _args, subscriber}, _from, items) do
      ref = make_ref()

      if name == ["patchwork", "thread", "sorted"] do
        Enum.each(items, &send(subscriber, {HighWire.SSB.Client, ref, {:item, &1}}))
        send(subscriber, {HighWire.SSB.Client, ref, {:item, %{"sync" => true}}})
      end

      {:reply, {:ok, ref}, items}
    end

    def handle_call({:call, _name, _args}, _from, items) do
      {:reply, {:error, :methodnotfound}, items}
    end
  end

  # Serves a paged roots stream the way the engine does — a page of rows,
  # newest first (reverse: true), then the marker that carries the next
  # cursor — followed by far more rows than the page asked for. The drain
  # must stop at the page, not read the surplus into the GenServer call.
  # The page here is the width the profile asks for: seven rows.
  defmodule PagedClient do
    @moduledoc false
    use GenServer

    def start(rows), do: GenServer.start_link(__MODULE__, rows)

    @impl true
    def init(rows), do: {:ok, rows}

    @impl true
    def handle_call({:stream, _name, _args, subscriber}, _from, rows) do
      ref = make_ref()
      {page, surplus} = Enum.split(rows, 7)

      Enum.each(page, &send(subscriber, {HighWire.SSB.Client, ref, {:item, &1}}))
      send(subscriber, {HighWire.SSB.Client, ref, {:item, %{"marker" => true, "resume" => 99}}})
      Enum.each(surplus, &send(subscriber, {HighWire.SSB.Client, ref, {:item, &1}}))
      send(subscriber, {HighWire.SSB.Client, ref, :done})

      {:reply, {:ok, ref}, rows}
    end

    def handle_call({:call, _name, _args}, _from, rows),
      do: {:reply, {:error, :methodnotfound}, rows}
  end

  # A stream exactly as scripted: the frames reach the subscriber in
  # order, the way they would come off the wire, and a script that ends
  # early leaves the stream open and silent.
  defmodule ScriptClient do
    @moduledoc false
    use GenServer

    def start(frames), do: GenServer.start_link(__MODULE__, frames)

    @impl true
    def init(frames), do: {:ok, frames}

    @impl true
    def handle_call({:stream, _name, _args, subscriber}, _from, frames) do
      ref = make_ref()
      Enum.each(frames, &send(subscriber, {HighWire.SSB.Client, ref, &1}))
      {:reply, {:ok, ref}, frames}
    end

    def handle_call({:call, _name, _args}, _from, frames),
      do: {:reply, {:error, :methodnotfound}, frames}
  end

  # A profile page must not read past what it asked for: the request asks
  # for seven; the page comes back seven wide with its cursor, however
  # many more rows the stream offers. It is also never answered inside the
  # call that asked: the rows are read in handle_info/3, because on a
  # connection busy with the heartbeat's reload they land seconds after
  # that call has already returned — and a page answered late is still
  # the page.
  describe "a profile page answers the caller when its rows land" do
    defp profile_state(client) do
      %{
        client: client,
        pages_client: nil,
        self_id: "@me.ed25519",
        follows: [],
        contact_keys: MapSet.new(),
        contact_edges: MapSet.new(),
        collapsed_contacts: %{by_group: %{}, rows: %{}},
        contacts_ref: nil,
        contacts_primed?: true,
        acc: [],
        messages: %{},
        blob_rev: 0,
        blob_ls_ref: nil,
        status: :ok,
        gen: 0,
        reload_timer: nil,
        pending: %{},
        pages: %{},
        abandoned: MapSet.new(),
        done_count: 0,
        profile_fetching?: false
      }
    end

    defp ask(state) do
      from = {self(), make_ref()}
      {:noreply, state} = Timeline.handle_call({:profile_feed, "@a.ed25519", nil}, from, state)
      {state, from}
    end

    # Rows newest first, the way the engine sends them under reverse: true.
    defp page_rows(count) do
      for i <- count..1//-1 do
        %{"key" => "%p#{i}.sha256", "timestamp" => 1_000 + i, "value" => %{"author" => "@a"}}
      end
    end

    # The frames the client already queued in this mailbox, read the way
    # the GenServer reads them when a call has returned without an answer.
    defp read(state, _ref, 0), do: state

    defp read(state, ref, n) do
      assert_received {HighWire.SSB.Client, ^ref, frame}
      {:noreply, state} = Timeline.handle_info({HighWire.SSB.Client, ref, frame}, state)
      read(state, ref, n - 1)
    end

    # Frames that arrive afterwards — the connection clearing is what
    # releases them — taken one handle_info at a time, as they would be.
    defp land(state, _ref, []), do: state

    defp land(state, ref, [row | rest]) when is_map(row) do
      {:noreply, state} = Timeline.handle_info({HighWire.SSB.Client, ref, {:item, row}}, state)
      land(state, ref, rest)
    end

    defp land(state, ref, [frame | rest]) do
      {:noreply, state} = Timeline.handle_info({HighWire.SSB.Client, ref, frame}, state)
      land(state, ref, rest)
    end

    test "a stream offering more rows than the page is cut at the page" do
      {:ok, client} = PagedClient.start(page_rows(500))
      state = profile_state(client)
      {state, from} = ask(state)
      {_tag, ask_ref} = from

      assert [{ref, record}] = Map.to_list(state.pages)
      assert record.acc == []

      # The rows reached the mailbox while the stream opened, and the call
      # has returned without an answer: they are read now, and the page
      # stops at its own width — seven rows plus the marker carrying the
      # cursor — however much more the stream is offering.
      state = read(state, ref, 8)

      assert_received {^ask_ref, page}
      assert length(page.rows) == 7
      assert Enum.sort_by(page.rows, & &1["timestamp"], :desc) == page.rows
      assert page.more
      assert page.resume == 99
      assert state.pages == %{}

      # The surplus rows are still in the mailbox, unread: the page took
      # seven rather than walking the whole stream. The rows run newest
      # first, so the surplus starts at p493.
      assert_received {HighWire.SSB.Client, ^ref, {:item, %{"key" => "%p493.sha256"}}}
    end

    test "rows held up behind the reload still answer the ask" do
      # The stream opens and then says nothing: the heartbeat's reload has
      # the shared connection, and these rows are queued behind its own
      # traffic. The call has already returned, so nothing but this
      # process is waiting on them.
      {:ok, client} = ScriptClient.start([])
      state = profile_state(client)
      {state, from} = ask(state)
      {_tag, ask_ref} = from

      assert [{ref, record}] = Map.to_list(state.pages)
      assert record.acc == []

      # The connection clears and the rows land, long after the ask.
      marker = %{"marker" => true, "resume" => 12}
      state = land(state, ref, page_rows(7) ++ [marker])

      assert_received {^ask_ref, page}
      assert length(page.rows) == 7
      assert Enum.sort_by(page.rows, & &1["timestamp"], :desc) == page.rows
      assert page.more
      assert page.resume == 12
      assert state.pages == %{}
    end

    test "history spent without a marker is the true end: rows, no cursor, no more" do
      {:ok, client} = ScriptClient.start([])
      state = profile_state(client)
      {state, from} = ask(state)
      {_tag, ask_ref} = from

      assert [{ref, _record}] = Map.to_list(state.pages)

      state = land(state, ref, page_rows(2) ++ [:done])

      assert_received {^ask_ref, page}
      assert length(page.rows) == 2
      assert Enum.sort_by(page.rows, & &1["timestamp"], :desc) == page.rows
      refute page.more
      assert page.resume == nil
      assert state.pages == %{}
    end

    test "a page whose rows never come is refused, and asked about only once" do
      {:ok, client} = ScriptClient.start([])
      state = profile_state(client)
      {state, from} = ask(state)
      {_tag, ask_ref} = from

      assert [{ref, _record}] = Map.to_list(state.pages)

      # The backstop: a stream that opened and went silent owes the caller
      # a refusal it can ask again against, rather than the wait running
      # the full length of the caller's own call.
      {:noreply, state} = Timeline.handle_info({:page_timeout, ref}, state)
      assert_received {^ask_ref, {:error, :timeout}}
      assert state.pages == %{}

      # The timer went with the answer, so its tick must not answer a
      # second time — one page, one reply.
      {:noreply, ^state} = Timeline.handle_info({:page_timeout, ref}, state)
      refute_received {^ask_ref, _}
    end

    test "rows still arriving after a page filled are dropped without a stray" do
      # The page is answered the moment it fills, but its stream is still
      # open: the engine offered more rows than the page asked for, and
      # the surplus keeps landing after the ref is forgotten. Each one
      # used to log a "stray item dropped"; now they are dropped quietly,
      # the way a timed-out page's stragglers are — the caller already
      # has its page.
      {:ok, client} = PagedClient.start(page_rows(500))
      state = profile_state(client)
      {state, from} = ask(state)
      {_tag, ask_ref} = from

      assert [{ref, _record}] = Map.to_list(state.pages)

      # The rows reached the mailbox while the stream opened. They are
      # read up to the fill, where the page answers and its ref goes.
      state = read(state, ref, 8)

      assert_received {^ask_ref, page}
      assert length(page.rows) == 7
      assert state.pages == %{}

      # The surplus lands after the answer. It answers nothing, changes
      # nothing, and — above all — logs nothing.
      surplus = Enum.drop(page_rows(500), 7)
      log = capture_debug(fn -> land(state, ref, surplus) end)
      refute log =~ "stray item dropped"

      # The same capture, against a ref that was never a page, still
      # logs: the silence above is the filled page's surplus
      # specifically, not a capture that saw nothing.
      stray_log = capture_debug(fn -> land(state, :never_a_page, page_rows(1)) end)
      assert stray_log =~ "stray item dropped"
    end

    test "rows still arriving after a page timed out are dropped without a stray" do
      # The engine cannot be told to stop a stream that is already open,
      # so the rows queued behind a page's timeout keep arriving after the
      # caller has been refused. Each one used to log a "stray item
      # dropped"; now they are dropped quietly, because the caller was
      # already answered and there is nothing to blame.
      {:ok, client} = ScriptClient.start([])
      state = profile_state(client)
      {state, from} = ask(state)
      {_tag, ask_ref} = from

      assert [{ref, _record}] = Map.to_list(state.pages)

      {:noreply, state} = Timeline.handle_info({:page_timeout, ref}, state)
      assert_received {^ask_ref, {:error, :timeout}}

      # The stragglers land after the give-up. They answer nothing, change
      # nothing, and — above all — log nothing. The suite runs at :error,
      # and capture_log's own level does not lift the primary one that
      # Logger.debug is filtered against, so the primary level is raised
      # for the length of each capture. This module is async: false, so
      # nothing else is logging through the change.
      log = capture_debug(fn -> land(state, ref, page_rows(3)) end)
      refute log =~ "stray item dropped"

      # The same capture, against a ref that was never a page, still logs:
      # the silence above is the abandoned page specifically, not a capture
      # that saw nothing.
      stray_log = capture_debug(fn -> land(state, :never_a_page, page_rows(1)) end)
      assert stray_log =~ "stray item dropped"
    end

    # Capture debug output by lifting the primary level for the duration.
    defp capture_debug(fun) do
      prev = Logger.level()
      Logger.configure(level: :debug)

      try do
        ExUnit.CaptureLog.capture_log(fun)
      after
        Logger.configure(level: prev)
      end
    end
  end

  # A profile page rides a connection of its own, for the reason the
  # contact drain has one: on the shared connection its rows queue behind
  # every stream the heartbeat's reload opens, and the page waits out
  # that queue rather than its own rows. So the page opens its stream on
  # the dedicated connection — and because each page remembers which
  # connection it rides, a connection dying takes only its own pages with
  # it, never the reader's whole request queue.
  describe "a profile page rides a dedicated connection" do
    defp with_pages_client(state, pages_client) do
      Map.put(state, :pages_client, pages_client)
    end

    test "the page's stream opens on the dedicated connection, not the shared one" do
      main = start_supervised!(%{id: :pages_main, start: {FakeClient, :start_link, [nil]}})

      dedicated =
        start_supervised!(%{id: :pages_dedicated, start: {FakeClient, :start_link, [nil]}})

      state = profile_state(main) |> with_pages_client(dedicated)
      {state, _from} = ask(state)

      assert [{_ref, page}] = Map.to_list(state.pages)
      assert page.client == dedicated

      assert [{["patchwork", "profile", "roots"], _args}] = FakeClient.streams(dedicated)
      assert FakeClient.streams(main) == []
    end

    test "the dedicated connection dying refuses only its own pages" do
      main = start_supervised!(%{id: :drop_main, start: {FakeClient, :start_link, [nil]}})

      dedicated =
        start_supervised!(%{id: :drop_dedicated, start: {FakeClient, :start_link, [nil]}})

      # Two pages are waiting: one that rode the dedicated connection
      # and one that fell back to the shared one, because the dial had
      # failed. Both are in flight when the dedicated connection goes.
      state = profile_state(main) |> with_pages_client(dedicated)
      {state, {_, dedicated_ask}} = ask(state)
      [dedicated_ref] = Map.keys(state.pages)

      shared_ref = make_ref()
      shared_ask = make_ref()
      shared_page = %{from: {self(), shared_ask}, client: main, acc: [], at: 0, timer: nil}
      state = put_in(state.pages[shared_ref], shared_page)

      assert state.pages[dedicated_ref].client == dedicated
      assert state.pages[shared_ref].client == main

      {:noreply, state} =
        Timeline.handle_info({:EXIT, dedicated, :closed}, state)

      # The page that rode the dead connection is refused now — its rows
      # are not coming, and the caller is owed a refusal it can ask
      # again against rather than a wait to its own give-up.
      assert_received {^dedicated_ask, {:error, :offline}}

      # The other page is untouched: its rows ride a healthy connection
      # and are still on their way.
      assert Map.keys(state.pages) == [shared_ref]
      refute_received {^shared_ask, _}
      assert state.pages_client == nil
    end

    test "the shared connection dying leaves dedicated-connection pages alone" do
      main = start_supervised!(%{id: :shared_main, start: {FakeClient, :start_link, [nil]}})

      dedicated =
        start_supervised!(%{id: :shared_dedicated, start: {FakeClient, :start_link, [nil]}})

      state = profile_state(main) |> with_pages_client(dedicated)
      {state, {_, ask_ref}} = ask(state)
      [page_ref] = Map.keys(state.pages)

      # The shared connection drops — a sidecar restart, a socket loss.
      # The reconnect takes the main client down, and with it the pages
      # that rode it; a page on the dedicated connection is not one of
      # them.
      {:noreply, state} = Timeline.handle_info({:EXIT, main, :closed}, state)

      refute_received {^ask_ref, _}
      assert Map.keys(state.pages) == [page_ref]
      assert state.client == nil
    end
  end

  # A roots page either carries history or carries an error — never an
  # empty final page dressed as one. Every failure arm here used to
  # return `%{rows: [], resume: nil, more: false}` inside an `{:ok, …}`,
  # which the view records as a loaded, finished page: a refused or
  # quiet stream read as history spent, and the reader was told the feed
  # had ended when the load had merely failed.
  describe "a feed page that fails reports the failure, never an empty last page" do
    defp feed_state(client) do
      %{
        client: client,
        pages_client: nil,
        self_id: "@me=.ed25519",
        messages: %{},
        pending: %{}
      }
    end

    defp root_item(n) do
      %{
        "key" => "%root#{n}.sha256",
        "timestamp" => 1_000 + n,
        "value" => %{
          "author" => "@a=.ed25519",
          "timestamp" => 1_000 + n,
          "content" => %{"type" => "post", "text" => "post #{n}"}
        }
      }
    end

    # A feed page answers from the frames that land after the ask, the
    # way a profile page does: the call returns without a reply and
    # handle_info takes the frames until the answer goes out.
    defp ask_page(state, view \\ :public) do
      from = {self(), make_ref()}
      {_tag, ask_ref} = from
      {:noreply, state} = Timeline.handle_call({:feed, view, nil}, from, state)
      [ref] = Map.keys(state.pages)
      await_page(state, ref, ask_ref)
    end

    defp await_page(state, ref, ask_ref) do
      receive do
        {^ask_ref, reply} ->
          {reply, state}

        {HighWire.SSB.Client, ^ref, frame} ->
          {:noreply, state} = Timeline.handle_info({HighWire.SSB.Client, ref, frame}, state)
          await_page(state, ref, ask_ref)
      after
        200 -> flunk("a page never answered")
      end
    end

    defp read_frames(state, _ref, 0), do: state

    defp read_frames(state, ref, n) do
      receive do
        {HighWire.SSB.Client, ^ref, frame} ->
          {:noreply, state} = Timeline.handle_info({HighWire.SSB.Client, ref, frame}, state)
          read_frames(state, ref, n - 1)
      after
        200 -> flunk("a frame never landed")
      end
    end

    test "no engine behind the client is an offline error" do
      {:reply, reply, _state} =
        Timeline.handle_call({:feed, :public, nil}, {self(), make_ref()}, feed_state(nil))

      assert reply == {:error, :offline}
    end

    test "a stream the engine refuses is a failure" do
      {:ok, client} = ScriptClient.start([{:error, :methodnotfound}])

      {reply, _state} = ask_page(feed_state(client))

      assert reply == {:error, :failed}
    end

    test "the profile page reports a refused stream the same way" do
      {:ok, client} = ScriptClient.start([{:error, :methodnotfound}])

      from = {self(), make_ref()}
      {_tag, ask_ref} = from

      # The stream opened, so the call returned without an answer and the
      # refusal rides the stream itself — it is read here, the way the
      # GenServer reads it, and the held page carries the failure out.
      {:noreply, state} =
        Timeline.handle_call({:profile_feed, "@a.ed25519", nil}, from, feed_state(client))

      assert [{ref, _page}] = Map.to_list(state.pages)

      {:noreply, state} =
        Timeline.handle_info({HighWire.SSB.Client, ref, {:error, :methodnotfound}}, state)

      assert_received {^ask_ref, {:error, :failed}}
      assert state.pages == %{}
    end

    test "a stream that opens and goes quiet is a timeout" do
      {:ok, client} = ScriptClient.start([])

      from = {self(), make_ref()}
      {_tag, ask_ref} = from
      {:noreply, state} = Timeline.handle_call({:feed, :public, nil}, from, feed_state(client))
      [ref] = Map.keys(state.pages)

      # The backstop, the way the caller's own give-up would reach it.
      {:noreply, state} = Timeline.handle_info({:page_timeout, ref}, state)

      assert_received {^ask_ref, {:error, :timeout}}
      assert state.pages == %{}
    end

    test "rows held up behind the reload still answer the ask" do
      # The stream opens and then says nothing: the heartbeat's reload has
      # the connection, and these rows are queued behind its own traffic.
      # The call has already returned, so the page waits rather than
      # giving up on a quiet second.
      {:ok, client} = ScriptClient.start([])
      state = feed_state(client)

      from = {self(), make_ref()}
      {_tag, ask_ref} = from
      {:noreply, state} = Timeline.handle_call({:feed, :public, nil}, from, state)
      [ref] = Map.keys(state.pages)

      state =
        Enum.reduce([root_item(1), root_item(2)], state, fn item, state ->
          {:noreply, state} =
            Timeline.handle_info({HighWire.SSB.Client, ref, {:item, item}}, state)

          state
        end)

      assert Map.has_key?(state.pages, ref)

      {:noreply, _state} = Timeline.handle_info({HighWire.SSB.Client, ref, :done}, state)

      assert_received {^ask_ref, page}
      assert length(page.rows) == 2
    end

    test "history spent without a marker is the true end: rows, no cursor, no more" do
      {:ok, client} = ScriptClient.start([{:item, root_item(1)}, {:item, root_item(2)}, :done])

      {page, _state} = ask_page(feed_state(client))

      assert length(page.rows) == 2
      refute page.more
      assert page.resume == nil
    end

    test "a full page carries its cursor forward" do
      marker = {:item, %{"marker" => true, "resume" => 77}}

      {:ok, client} = ScriptClient.start([{:item, root_item(1)}, marker, :done])

      {page, _state} = ask_page(feed_state(client))

      assert Enum.map(page.rows, & &1.msg["key"]) == ["%root1.sha256"]
      assert page.more
      assert page.resume == 77
    end

    test "a feed-tab page keeps the engine's newest-first order" do
      # The engine answers reverse: true newest first. The page must keep
      # that order for the feed tab, which does not sort the rows again.
      marker = {:item, %{"marker" => true, "resume" => 77}}

      frames = [
        {:item, root_item(3)},
        {:item, root_item(2)},
        {:item, root_item(1)},
        marker,
        :done
      ]

      {:ok, client} = ScriptClient.start(frames)

      {page, _state} = ask_page(feed_state(client))

      assert Enum.map(page.rows, & &1.msg["key"]) == [
               "%root3.sha256",
               "%root2.sha256",
               "%root1.sha256"
             ]

      assert page.more
      assert page.resume == 77
    end

    test "the public wrapper passes the failure through unwrapped" do
      # The app's own Timeline runs engine-off under test; a failure
      # arriving as {:error, …} is the contract the view's case stands
      # on — wrapped in {:ok, …} it would read as a page.
      assert {:error, :offline} = Timeline.feed(:public, nil)
    end

    # The engine honors the limit a page asks for, but the page answers
    # the moment it fills — and a page that times out answers long
    # before. Either way the stream stays open and its surplus frames
    # arrive later, with nothing left to file them under. They are
    # dropped without a log line, the way a profile page's are: one
    # "stray item dropped" apiece is a log line about nothing, and a
    # full page's worth of them is a flood.
    test "surplus frames from a page that filled land without a stray" do
      # Thirty-one rows for a thirty-wide page: the page answers on the
      # thirty-first, and the stream goes on offering after that.
      rows = Enum.map(1..40, &root_item/1)
      {:ok, client} = ScriptClient.start(Enum.map(rows, &{:item, &1}))
      state = feed_state(client)

      from = {self(), make_ref()}
      {_tag, ask_ref} = from
      {:noreply, state} = Timeline.handle_call({:feed, :public, nil}, from, state)
      [ref] = Map.keys(state.pages)
      {page, state} = await_page(state, ref, ask_ref)

      # The page is the width it asked for however much the stream had
      # to offer — the surplus is not in it.
      assert length(page.rows) == 30
      refute Enum.any?(page.rows, &(&1.msg["key"] == "%root40.sha256"))
      assert [^ref] = MapSet.to_list(state.abandoned)

      log =
        capture_debug(fn ->
          {:noreply, _state} =
            Timeline.handle_info({HighWire.SSB.Client, ref, {:item, root_item(41)}}, state)

          # The stream's own end clears the entry: nothing is left to
          # remember, and the next page asked for starts clean.
          {:noreply, state} =
            Timeline.handle_info({HighWire.SSB.Client, ref, :done}, state)

          assert MapSet.size(state.abandoned) == 0
        end)

      refute log =~ "stray item dropped"
    end

    test "a drain that gives up remembers its ref, so its rows stay quiet too" do
      # A stream that goes quiet mid-page leaves the caller refused a
      # timeout — and the rows the engine had already queued land
      # afterwards, with the page answered and nothing to file them
      # under. This is the shape that flooded the log: one feed's whole
      # page arriving as strays.
      {:ok, client} = ScriptClient.start(Enum.map(1..5, &{:item, root_item(&1)}))
      state = feed_state(client)

      from = {self(), make_ref()}
      {_tag, ask_ref} = from
      {:noreply, state} = Timeline.handle_call({:feed, :public, nil}, from, state)
      [ref] = Map.keys(state.pages)

      # Five rows land, then the stream goes quiet: no fill, no end.
      state = read_frames(state, ref, 5)
      {:noreply, state} = Timeline.handle_info({:page_timeout, ref}, state)

      assert_received {^ask_ref, {:error, :timeout}}
      assert [^ref] = MapSet.to_list(state.abandoned)

      log =
        capture_debug(fn ->
          {:noreply, state} =
            Timeline.handle_info({HighWire.SSB.Client, ref, {:item, root_item(6)}}, state)

          # The ref stays remembered until the stream's own end, so
          # every frame behind the give-up is dropped the same way.
          {:noreply, state} =
            Timeline.handle_info({HighWire.SSB.Client, ref, {:item, root_item(7)}}, state)

          assert MapSet.member?(state.abandoned, ref)
        end)

      refute log =~ "stray item dropped"
    end
  end

  describe "fork replies (reply-to-a-reply)" do
    # The patchwork fork shape: the reply pins root to the message it
    # answers, with fork naming the thread (and one sibling leaving the
    # fork field off, reachable only by walking the root chain).
    defp fork_window do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      reply =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      fork =
        msg("@c=.ed25519", "%f=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"],
          "fork" => "%r=.sha256"
        })

      sibling =
        msg("@d=.ed25519", "%s=.sha256", 3_500, %{
          "type" => "post",
          "text" => "third",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"]
        })

      stranger =
        msg("@e=.ed25519", "%x=.sha256", 4_000, %{
          "type" => "post",
          "text" => "elsewhere",
          "root" => "%zz=.sha256",
          "branch" => ["%zz=.sha256"],
          "fork" => "%zz=.sha256"
        })

      [root, reply, fork, sibling, stranger]
    end

    # Serves the thread view and answers `get` from a map of bodies, so a
    # reply the view does not carry can still be fetched by its key.
    defmodule SentClient do
      @moduledoc false
      use GenServer

      # `listener`, when given, is told every key a `get` asks for, so a
      # test can check that a message in hand is never fetched.
      def start(items, bodies, listener \\ nil),
        do: GenServer.start_link(__MODULE__, {items, bodies, listener})

      @impl true
      def init({items, bodies, listener}), do: {:ok, {items, bodies, listener}}

      @impl true
      def handle_call({:stream, name, _args, subscriber}, _from, {items, bodies, listener}) do
        ref = make_ref()

        if name == ["patchwork", "thread", "sorted"] do
          Enum.each(items, &send(subscriber, {HighWire.SSB.Client, ref, {:item, &1}}))
          send(subscriber, {HighWire.SSB.Client, ref, {:item, %{"sync" => true}}})
        end

        {:reply, {:ok, ref}, {items, bodies, listener}}
      end

      def handle_call({:call, ["get"], [%{"id" => key}]}, _from, {items, bodies, listener}) do
        if is_pid(listener), do: send(listener, {:client_get, key})

        reply =
          case Map.fetch(bodies, key) do
            {:ok, value} -> {:ok, value}
            :error -> {:ok, %{"message" => "message not found", "name" => "Error"}}
          end

        {:reply, reply, {items, bodies, listener}}
      end

      def handle_call({:call, _name, _args}, _from, {items, bodies, listener}) do
        {:reply, {:error, :methodnotfound}, {items, bodies, listener}}
      end
    end

    defp post_call(client, key) do
      st = %{client: client, messages: %{messages: fork_window()}}
      {:reply, post, _st} = Timeline.handle_call({:post, key}, {self(), make_ref()}, st)
      post
    end

    test "a reply just sent is seated before the view or the window carries it" do
      # The engine acks a publish before its thread view (and this
      # process's own window) has folded the reply in, so the page that
      # just sent it read a thread without it and kept the old thread on
      # screen until a reload. The page's own key is fetched and seated
      # under the message it answers, so the answer shows at once.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      sent =
        msg("@me=.ed25519", "%sent=.sha256", 4_000, %{
          "type" => "post",
          "text" => "the answer",
          "root" => "%r=.sha256",
          "branch" => "%a=.sha256"
        })

      {:ok, client} = SentClient.start([parent], %{"%sent=.sha256" => sent["value"]})
      st = %{client: client, messages: %{messages: [root, parent]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%r=.sha256", ["%sent=.sha256"]}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%sent=.sha256"]
    end

    test "a sent reply whose root names its parent seats in the thread" do
      # Some clients put the message being answered in `root` instead of
      # the thread head. Root equality drops that reply before seating,
      # so the sent key is tested the way seating tests it: the chain
      # walk reads the parent's own root and reaches the head.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      sent =
        msg("@me=.ed25519", "%sent=.sha256", 4_000, %{
          "type" => "post",
          "text" => "the answer",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"]
        })

      {:ok, client} = SentClient.start([parent], %{"%sent=.sha256" => sent["value"]})
      st = %{client: client, messages: %{messages: [root, parent]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%r=.sha256", ["%sent=.sha256"]}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%sent=.sha256"]
    end

    test "a reply the thread read already carries is not fetched" do
      # A reload reads a thread whose view names the page's own reply. A
      # `get` for that key would be a round trip for a message in hand, so
      # only keys the read left out are fetched.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      sent =
        msg("@me=.ed25519", "%sent=.sha256", 4_000, %{
          "type" => "post",
          "text" => "the answer",
          "root" => "%r=.sha256",
          "branch" => ["%a=.sha256"]
        })

      {:ok, client} = SentClient.start([parent, sent], %{}, self())
      st = %{client: client, messages: %{messages: [root, parent]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%r=.sha256", ["%sent=.sha256"]}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%sent=.sha256"]
      refute_received {:client_get, "%sent=.sha256"}
    end

    test "the window fallback seats forks after the message they answer" do
      post = post_call(nil, "%f=.sha256")

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "a reply never seats above the parent the engine's view left out" do
      # The engine lists a fork's answer (root is the head, branch is the
      # fork) but not the fork itself, which lives only in the window.
      # Inserting the fork behind the last seated descendant of its parent
      # put it *after* its own already-seated child, so the reader saw an
      # indented answer with nothing above it and its parent further down.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%f=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      fork =
        msg("@c=.ed25519", "%k=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%f=.sha256",
          "branch" => ["%f=.sha256"],
          "fork" => "%r=.sha256"
        })

      child =
        msg("@d=.ed25519", "%ch=.sha256", 4_000, %{
          "type" => "post",
          "text" => "third",
          "root" => "%r=.sha256",
          "branch" => ["%k=.sha256"]
        })

      {:ok, client} = ThreadClient.start([parent, child])
      st = %{client: client, messages: %{messages: [root, parent, fork, child]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%f=.sha256", 0},
               {"%k=.sha256", 1},
               {"%ch=.sha256", 2}
             ]
    end

    test "sibling subtrees stay whole instead of interleaving by time" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      replies =
        for {key, parent, at} <- [
              {"%one-a=.sha256", "%one=.sha256", 3_000},
              {"%two-a=.sha256", "%two=.sha256", 3_500},
              {"%one=.sha256", "%r=.sha256", 2_000},
              {"%two=.sha256", "%r=.sha256", 2_500}
            ] do
          msg("@b=.ed25519", key, at, %{
            "type" => "post",
            "text" => key,
            "root" => "%r=.sha256",
            "branch" => [parent]
          })
        end

      # The engine's list answers the second branch before it names the
      # first one's parent; the page must follow the tree, not that list.
      {:ok, client} = ThreadClient.start(replies)
      st = %{client: client, messages: %{messages: [root | replies]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%one=.sha256", 0},
               {"%one-a=.sha256", 1},
               {"%two=.sha256", 0},
               {"%two-a=.sha256", 1}
             ]
    end

    test "a reply just published under a reply seats under it, not at its level" do
      # The click on Reply under an extant reply publishes an answer with
      # root at the thread's head and branch at the reply picked, and the
      # engine's thread view hands a just-published message over last. The
      # page must seat it under the message it answers, not leave it
      # indented at the bottom under unrelated root-level replies.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      first =
        msg("@b=.ed25519", "%one=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      later =
        msg("@c=.ed25519", "%two=.sha256", 2_500, %{
          "type" => "post",
          "text" => "later",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      answer =
        msg("@a=.ed25519", "%n=.sha256", 3_000, %{
          "type" => "post",
          "text" => "answer",
          "root" => "%r=.sha256",
          "branch" => ["%one=.sha256"]
        })

      {:ok, client} = ThreadClient.start([first, later, answer])
      st = %{client: client, messages: %{messages: [root, first, later, answer]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      # The answer makes %one's branch the one that last spoke, so it is
      # drawn after the quieter %two it had started before.
      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%two=.sha256", 0},
               {"%one=.sha256", 0},
               {"%n=.sha256", 1}
             ]
    end

    test "the thread ends with its newest reply, not a root reply that started later" do
      # A branch that kept being answered belongs at the end of the
      # thread. Ordering siblings by their own timestamps put a quiet root
      # reply that started later below that whole branch, so the page ended
      # on a message older than the answers drawn above it.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      quiet =
        msg("@b=.ed25519", "%q=.sha256", 2_000, %{
          "type" => "post",
          "text" => "quiet",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      started =
        msg("@c=.ed25519", "%s=.sha256", 2_500, %{
          "type" => "post",
          "text" => "started",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      later =
        msg("@d=.ed25519", "%l=.sha256", 3_000, %{
          "type" => "post",
          "text" => "later",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      answer =
        msg("@e=.ed25519", "%n=.sha256", 4_000, %{
          "type" => "post",
          "text" => "answer",
          "root" => "%r=.sha256",
          "branch" => ["%s=.sha256"]
        })

      st = %{client: nil, messages: %{messages: [root, quiet, started, later, answer]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%q=.sha256", 0},
               {"%l=.sha256", 0},
               {"%s=.sha256", 0},
               {"%n=.sha256", 1}
             ]
    end

    test "a restart with a silent engine seats the window's nested reply from the graph" do
      # After a restart the window may hold the reply but not the message
      # it answers, and the engine's thread view may answer nothing. The
      # feed row still counted it, and the persisted graph still knows
      # whose conversation it is and which message it answers, so the
      # page draws it at the depth its parent gave it.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      nested =
        msg("@c=.ed25519", "%n=.sha256", 3_000, %{
          "type" => "post",
          "text" => "nested",
          "root" => "%p=.sha256",
          "branch" => ["%p=.sha256"]
        })

      roots = %{"%p=.sha256" => "%r=.sha256", "%n=.sha256" => "%r=.sha256"}
      parents = %{"%n=.sha256" => "%p=.sha256", "%p=.sha256" => "%r=.sha256"}

      st = %{
        client: nil,
        acc: [root, nested],
        pending: %{},
        messages: %{messages: [root, nested]},
        thread_roots: roots,
        thread_parents: parents
      }

      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      # root → %p (depth 1) → %n (2); the page holds neither %p nor the
      # chain above it, so only the stored links can place %n this deep.
      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [{"%n=.sha256", 2}]
    end

    test "a thread whose engine view lists its root shows it once" do
      # patchwork.thread.sorted can list the thread's head among the
      # replies; the page draws the root already, so a second copy would
      # read as a depth-0 reply and add one to the reply count.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      reply =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      {:ok, client} = ThreadClient.start([root, reply, reply])
      st = %{client: client, messages: %{messages: [root]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256"]
      assert Enum.map(post.replies, & &1.thread_depth) == [0]
      assert post.complete
    end

    test "a thread read that never finishes is reported as unfinished" do
      # Right after a reply is published the engine can still be folding
      # it, and a stream that goes quiet answers with part of the thread.
      # The page must be able to tell that from the whole of it: a reply
      # seated against a chain that stops short lands in the wrong place.
      [root, reply | _] = fork_window()
      {:ok, client} = GhostClient.start_link(nil)
      st = %{client: client, messages: %{messages: [root, reply]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      refute post.complete
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256"]
    end

    test "a walk that reaches a message naming no parent is resolved" do
      # The head of a thread names no parent, which is the walk's natural
      # end — not a hop that could not be read.
      [root, reply | _] = fork_window()
      {:ok, client} = ThreadClient.start([root, reply])
      st = %{client: client, messages: %{messages: [root, reply]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert post.complete
    end

    test "a walk that cannot read a parent does not pass for the thread head" do
      # Opening a page at a reply walks up to the thread's head. A parent
      # the engine will not answer cuts the walk short, and the reply the
      # path named must not then be drawn as a thread of its own.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      orphan =
        msg("@c=.ed25519", "%orphan=.sha256", 9_000, %{
          "type" => "post",
          "text" => "answer to a message I cannot read",
          "root" => "%r=.sha256",
          "branch" => "%missing=.sha256"
        })

      # The thread view answers in full, so only the walk is unfinished.
      {:ok, client} = ThreadClient.start([root, orphan])
      st = %{client: client, messages: %{messages: [root, orphan]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%orphan=.sha256"}, {self(), make_ref()}, st)

      assert post.root["key"] == "%orphan=.sha256"
      refute post.complete
    end

    test "a thread with no replies is a finished read" do
      # An empty answer is the whole of a thread that has no replies. It
      # is not a read the page has to keep waiting on.
      [root | _] = fork_window()
      {:ok, client} = ThreadClient.start([])
      st = %{client: client, messages: %{messages: [root]}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert post.replies == []
      assert post.complete
    end

    test "a row and its thread page count the same replies" do
      # The roots rollup counts only what the engine's thread view seated;
      # the window also carries a fork the page renders. The row must show
      # the page's total, not a second one of its own.
      [root, reply, fork | _] = fork_window()

      item = %{
        "key" => root["key"],
        "value" => root["value"],
        "timestamp" => root["timestamp"],
        "totalReplies" => 1,
        "latestReplies" => [reply]
      }

      {:ok, client} = ScriptClient.start([{:item, item}, :done])

      state = %{
        client: client,
        pages_client: nil,
        self_id: "@me=.ed25519",
        messages: %{messages: [root, reply, fork]},
        pending: %{}
      }

      {page, _state} = ask_page(state)

      assert [row] = page.rows

      {:reply, post, _state} =
        Timeline.handle_call({:post, root["key"]}, {self(), make_ref()}, %{
          client: nil,
          messages: %{messages: [root, reply, fork]}
        })

      assert row.replies == Timeline.reply_count(post.replies)
      assert row.replies == 2
      assert Timeline.reply_summary(row.replies) == "a few replies"
    end

    test "a big thread is counted the way people count" do
      assert Timeline.reply_summary(0) == "no replies"
      assert Timeline.reply_summary(1) == "single reply"
      assert Timeline.reply_summary(3) == "a few replies"
      assert Timeline.reply_summary(9) == "several replies"
      assert Timeline.reply_summary(12) == "a dozen replies"
      assert Timeline.reply_summary(20) == "a couple dozen replies"

      for count <- [99, 100, 101] do
        assert Timeline.reply_summary(count) == "dozens of replies"
      end

      assert Timeline.reply_summary(250) == "hundreds of replies"
      assert Timeline.reply_summary(4_000) == "thousands of replies"
      assert Timeline.reply_summary(40_000) == "tens of thousands of replies"
      assert Timeline.reply_summary(400_000) == "hundreds of thousands of replies"
      assert Timeline.reply_summary(4_000_000) == "millions of replies"
      assert Timeline.reply_summary(4_000_000_000) == "billions of replies"
    end

    test "each reply carries its hop count from the root" do
      # The chain the post viewer indents by: a root reply is 0, a fork
      # answering a reply is 1, and a fork answering that fork is 2.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      reply =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      fork =
        msg("@c=.ed25519", "%f=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"],
          "fork" => "%r=.sha256"
        })

      deep =
        msg("@d=.ed25519", "%g=.sha256", 4_000, %{
          "type" => "post",
          "text" => "third",
          "root" => "%f=.sha256",
          "branch" => ["%f=.sha256"],
          "fork" => "%r=.sha256"
        })

      st = %{client: nil, messages: %{messages: [root, reply, fork, deep]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%a=.sha256", 0},
               {"%f=.sha256", 1},
               {"%g=.sha256", 2}
             ]
    end

    test "a reply that names its parent in branch threads under it at any depth" do
      # The shape this app publishes: root is the thread's head and branch
      # names the message answered. Reading root alone made every answer a
      # depth-0 sibling of the message it answers.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      first =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      second =
        msg("@c=.ed25519", "%b=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%r=.sha256",
          "branch" => ["%a=.sha256"]
        })

      third =
        msg("@d=.ed25519", "%c=.sha256", 4_000, %{
          "type" => "post",
          "text" => "third",
          "root" => "%r=.sha256",
          "branch" => ["%b=.sha256"]
        })

      st = %{client: nil, messages: %{messages: [root, first, second, third]}, thread_roots: %{}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%a=.sha256", 0},
               {"%b=.sha256", 1},
               {"%c=.sha256", 2}
             ]
    end

    test "a previewed reply that answers another reply names it" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      first =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      second =
        msg("@c=.ed25519", "%b=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%r=.sha256",
          "branch" => ["%a=.sha256"]
        })

      [row] = Timeline.build_feed([root, first, second], "@me", %{})

      assert Enum.map(row.recent, &{&1["key"], &1[:reply_to]}) == [
               {"%b=.sha256", "%a=.sha256"},
               {"%a=.sha256", nil}
             ]
    end

    test "a reply naming several parents threads under the last one named" do
      # A merge reply names every message it answers. One of them has to
      # carry the indentation: the last key named is the parent, and depth
      # counts from it — so a reply answering both a reply and that reply's
      # parent sits one deeper than the reply, not level with it.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      first =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      second =
        msg("@c=.ed25519", "%b=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%r=.sha256",
          "branch" => ["%a=.sha256"]
        })

      merge =
        msg("@d=.ed25519", "%m=.sha256", 4_000, %{
          "type" => "post",
          "text" => "both",
          "root" => "%r=.sha256",
          "branch" => ["%a=.sha256", "%b=.sha256"]
        })

      st = %{client: nil, messages: %{messages: [root, first, second, merge]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, &{&1["key"], &1.thread_depth}) == [
               {"%a=.sha256", 0},
               {"%b=.sha256", 1},
               {"%m=.sha256", 2}
             ]

      # The feed's preview names the same parent the page indents under.
      [row] = Timeline.build_feed([root, first, second, merge], "@me", %{})
      assert [%{"key" => "%m=.sha256"} = preview | _] = row.recent
      assert preview[:reply_to] == "%b=.sha256"
    end

    test "the thread graph keeps the head after the parent leaves the window" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      # A fold while the parent is still in the window records its head.
      roots = Timeline.fold_thread_roots([root, parent], %{})
      assert roots["%a=.sha256"] == "%r=.sha256"

      # A reply answering the now-absent parent is still part of its
      # conversation: the skeleton answers what the bodies no longer can.
      fork =
        msg("@c=.ed25519", "%f=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"]
        })

      assert Timeline.thread_root(fork, %{}, roots) == "%r=.sha256"
    end

    test "a reply that names something which is not a post stands on its own" do
      # A contact message named as a reply's root: the contact is not a
      # head, so nothing hangs from it. Treating its key as one drew the
      # contact twice — as the contact it is, and as a thread whose only
      # content was the reply.
      contact =
        msg("@a=.ed25519", "%c=.sha256", 1_000, %{
          "type" => "contact",
          "contact" => "@b=.ed25519",
          "following" => true
        })

      reply =
        msg("@b=.ed25519", "%p=.sha256", 2_000, %{
          "type" => "post",
          "text" => "answering a contact message makes no thread",
          "root" => "%c=.sha256"
        })

      rows = Timeline.build_feed([contact, reply], nil, %{})

      assert Enum.count(rows, &(&1.kind == :contact)) == 1
      refute Enum.any?(rows, &(&1.kind == :thread))
      assert [post] = Enum.filter(rows, &(&1.kind == :post))
      assert post.msg["key"] == "%p=.sha256"
    end

    test "an edit of something which is not a post heads no thread" do
      contact =
        msg("@a=.ed25519", "%c=.sha256", 1_000, %{
          "type" => "contact",
          "contact" => "@b=.ed25519",
          "following" => true
        })

      edit =
        msg("@b=.ed25519", "%e=.sha256", 2_000, %{
          "type" => "post-edit",
          "revisionRoot" => "%c=.sha256",
          "text" => "a revision of a contact edit"
        })

      rows = Timeline.build_feed([contact, edit], nil, %{})

      assert Enum.count(rows, &(&1.kind == :contact)) == 1

      refute Enum.any?(rows, fn row ->
               row.kind == :thread and Map.get(row, :root_key) == "%c=.sha256"
             end)
    end

    test "an about of something which is not a post heads no thread" do
      tag =
        msg("@a=.ed25519", "%t=.sha256", 1_000, %{
          "type" => "tag",
          "root" => "%t=.sha256",
          "tag" => "music"
        })

      about =
        msg("@b=.ed25519", "%u=.sha256", 2_000, %{
          "type" => "about",
          "about" => "%t=.sha256",
          "name" => "a label for that tag"
        })

      rows = Timeline.build_feed([tag, about], nil, %{})

      refute Enum.any?(rows, fn row ->
               row.kind == :thread and Map.get(row, :root_key) == "%t=.sha256"
             end)
    end

    test "a stored root the window can walk past does not split the conversation" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      reply =
        msg("@c=.ed25519", "%l=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"]
        })

      # A fold ran before the head reached the window, so the graph names
      # this reply's parent as its thread. The window holds the chain above
      # that parent now, and the feed follows it to the head: one row, not
      # a row for the parent and another for the head.
      roots = %{"%l=.sha256" => "%a=.sha256"}

      [row] = Timeline.build_feed([root, parent, reply], "@me", %{}, roots)
      assert row.root_key == "%r=.sha256"
      assert row.replies == 2
    end

    test "a stored root the window cannot place gives way to the message's chain" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      # The reply names the head itself; the graph still remembers a parent
      # that has since left the window, from a fold that ran before the
      # reply was read with its root in hand.
      reply =
        msg("@b=.ed25519", "%l=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256"
        })

      roots = %{"%l=.sha256" => "%gone=.sha256"}

      [row] = Timeline.build_feed([root, reply], "@me", %{}, roots)
      assert row.root_key == "%r=.sha256"
      assert row.replies == 1
    end

    test "a root cycle is seated instead of recursing forever" do
      # Two replies naming each other in root is malformed, not merely
      # deep: without a seen set the seat walk would recurse until the
      # Timeline process died, taking its callers with it. The cycle must
      # end the walk and both replies must still be drawn.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      a =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "one",
          "root" => "%b=.sha256",
          "branch" => ["%b=.sha256"],
          "fork" => "%r=.sha256"
        })

      b =
        msg("@c=.ed25519", "%b=.sha256", 3_000, %{
          "type" => "post",
          "text" => "two",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"],
          "fork" => "%r=.sha256"
        })

      st = %{client: nil, messages: %{messages: [root, a, b]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%b=.sha256"]

      assert Enum.all?(
               post.replies,
               &(is_integer(&1.thread_depth) and &1.thread_depth <= Timeline.thread_root_depth())
             )
    end

    test "reply counts belong to the thread, not the parent a fork names" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      reply =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      fork =
        msg("@c=.ed25519", "%f=.sha256", 3_000, %{
          "type" => "post",
          "text" => "second",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"],
          "fork" => "%r=.sha256"
        })

      # Counting raw roots credited the fork's parent instead, leaving the
      # thread's own total short by every nested reply.
      assert Timeline.reply_counts([root, reply, fork]) == %{"%r=.sha256" => 2}
    end

    test "a get that answers with the engine's error map still resolves the thread" do
      # A missing message comes back {:ok, %{"message" => "message not
      # found", "name" => "Error", ...}} — an error map, not a message.
      # Treating it as a message stopped the root walk at that ghost, so
      # opening a midlevel link rendered it (empty) with no thread above
      # it even though every ancestor sat in the window. The window copy
      # must win over the ghost.
      client = start_supervised!({GhostClient, nil})
      post = post_call(client, "%f=.sha256")

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "engine replies merge with the window's forks, stranger threads stay out" do
      engine_reply =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      client = ThreadClient.start([engine_reply])
      post = post_call(client, "%f=.sha256")

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "opening on the thread root pulls the forks in too" do
      client = ThreadClient.start([])
      post = post_call(client, "%r=.sha256")

      assert post.root["key"] == "%r=.sha256"
      # empty stream falls back to the window's plain reply, and the
      # root view — the feed row's own click target — gains the forks;
      # the stranger's thread never leaks in
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "a silent thread view seats the window instead of holding the page" do
      # The engine can take seconds to answer a thread view — or never
      # close the stream at all. A thread the window already carries must
      # open on the window's replies instead of waiting the old 8s out.
      client = start_supervised!({GhostClient, nil})

      {us, post} = :timer.tc(fn -> post_call(client, "%r=.sha256") end)

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
      assert us < 2_000_000
      # A view that never finished is the one case that is unsettled.
      refute post.complete
    end

    test "a finished view that names no reply is settled, not unfinished" do
      # The engine answered in full and named no reply, while the window
      # holds three. Reading a finished answer with nothing in it as
      # unsettled is the inversion: it retried a view that had already
      # answered and held the drawn thread for the whole sent-reply hold,
      # so a reply the window carried stayed off the page.
      {:ok, client} = ThreadClient.start([])

      post = post_call(client, "%r=.sha256")

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
      assert post.complete
    end

    test "a message the path names is the page's focus" do
      # The reader clicked that reply in the feed, so the page opens on
      # it instead of on the thread's first message.
      post = post_call(nil, "%f=.sha256")

      assert post.focus == "%f=.sha256"
    end

    test "the thread head names nothing: the page opens on it" do
      post = post_call(nil, "%r=.sha256")

      assert post.root["key"] == "%r=.sha256"
      assert post.focus == nil
    end

    test "a nested reply stays on the page when its parent came from the thread" do
      # The feed promised this reply, but the reader's window never
      # carried the message it answers — only the engine's thread did.
      # It must not vanish from the page the row opens.
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      parent =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      nested =
        msg("@c=.ed25519", "%n=.sha256", 3_000, %{
          "type" => "post",
          "text" => "nested",
          "root" => "%a=.sha256",
          "branch" => ["%a=.sha256"]
        })

      {:ok, client} = ThreadClient.start([parent])
      st = %{client: client, messages: %{messages: [nested, root]}}

      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert post.root["key"] == "%r=.sha256"
      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%n=.sha256"]
    end

    test "an edit names the post it revises, never itself" do
      # An edit keys its own feed row, so the path can arrive naming a
      # message the thread does not hold — and the message on the page
      # is the one the edit revised.
      edit =
        msg("@b=.ed25519", "%e=.sha256", 4_000, %{
          "type" => "post-edit",
          "root" => "%r=.sha256",
          "revisionRoot" => "%f=.sha256",
          "revisionBranch" => ["%a=.sha256"],
          "text" => "second, revised"
        })

      st = %{client: nil, messages: %{messages: [edit | fork_window()]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%e=.sha256"}, {self(), make_ref()}, st)

      assert post.focus == "%f=.sha256"
      # the edit itself never joins the thread it revised
      refute "%e=.sha256" in Enum.map(post.replies, & &1["key"])
    end

    test "an edit that names no revision names nothing" do
      # Nothing here says which message such an edit revised, so the
      # page opens at the top rather than guessing at a reply.
      edit =
        msg("@b=.ed25519", "%e=.sha256", 4_000, %{
          "type" => "post-edit",
          "root" => "%r=.sha256",
          "text" => "second, revised"
        })

      st = %{client: nil, messages: %{messages: [edit | fork_window()]}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%e=.sha256"}, {self(), make_ref()}, st)

      assert post.focus == nil
    end

    test "the settled acc window feeds the page even when the payload copy is empty" do
      st = %{client: nil, acc: fork_window(), pending: %{}, messages: %{messages: []}}
      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "an empty acc mid-reload falls back to the last payload's window" do
      st = %{
        client: nil,
        acc: [],
        pending: %{make_ref() => :feed},
        messages: %{messages: fork_window()}
      }

      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "a half-streamed acc mid-reload also falls back to the last payload's window" do
      # open_windows resets acc and refills it across the stream; a page
      # opened mid-reload must not seat replies from that partial window
      # when the previous payload still holds a complete one
      partial = fork_window() |> Enum.reject(&(&1["key"] == "%s=.sha256"))

      st = %{
        client: nil,
        acc: partial,
        pending: %{make_ref() => :feed},
        messages: %{messages: fork_window()}
      }

      {:reply, post, _st} = Timeline.handle_call({:post, "%r=.sha256"}, {self(), make_ref()}, st)

      assert Enum.map(post.replies, & &1["key"]) == ["%a=.sha256", "%f=.sha256", "%s=.sha256"]
    end

    test "the root walk stops at the depth cap instead of walking a huge chain" do
      # A reply's root is the thread head and a fork's root is its parent
      # — one or two hops. A chain far deeper than that is malformed or
      # hostile, and every hop can be a remote get, so the walk must give
      # up at the cap and seat what it has reached rather than fanning out.
      cap = Timeline.thread_root_depth()
      length = cap + 40

      chain =
        for n <- 1..length do
          root = if n == 1, do: nil, else: "%c#{n - 1}=.sha256"
          content = %{"type" => "post", "text" => "link #{n}"}
          content = if root, do: Map.put(content, "root", root), else: content
          msg("@a=.ed25519", "%c#{n}=.sha256", n, content)
        end

      st = %{client: nil, messages: %{messages: chain}}

      {:reply, post, _st} =
        Timeline.handle_call({:post, "%c#{length}=.sha256"}, {self(), make_ref()}, st)

      # The walk climbed the full budget then stopped, landing on the
      # message `cap` hops up — not the true head at %c1.
      assert post.root["key"] == "%c#{length - cap}=.sha256"
    end
  end

  describe "the stored thread graph" do
    setup do
      # The suite's graph is the application's own instance; a hand-built
      # finalize writes through it, so each test starts from empty.
      HighWire.ThreadGraph.rewrite(%{})
      on_exit(fn -> HighWire.ThreadGraph.rewrite(%{}) end)
      :ok
    end

    test "a finalize writes the chains the next start reads" do
      root = msg("@a=.ed25519", "%r=.sha256", 1_000, %{"type" => "post", "text" => "op"})

      reply =
        msg("@b=.ed25519", "%a=.sha256", 2_000, %{
          "type" => "post",
          "text" => "first",
          "root" => "%r=.sha256",
          "branch" => ["%r=.sha256"]
        })

      st = drain_state(acc: [root, reply], pending: %{123 => "@me.ed25519"})
      {:noreply, _st} = Timeline.handle_info({Client, 123, :done}, st)

      stored = HighWire.ThreadGraph.load()
      assert stored["%a=.sha256"] == "%r=.sha256"
      assert stored["%r=.sha256"] == "%r=.sha256"

      # The other half of the graph: what the reply answers, so the next
      # start can indent it even when the root's window is thin.
      assert HighWire.ThreadGraph.parents()["%a=.sha256"] == "%r=.sha256"
    end
  end

  describe "publish ack injects into the window" do
    # A publish is held until the engine answers, and the answer is what
    # folds into the window: hand it in and take the state it settled.
    defp publish_and_settle(state, content) do
      {:noreply, %{publish_waits: waits} = waiting} =
        Timeline.handle_call({:publish_content, content}, {self(), make_ref()}, state)

      [{tag, _wait}] = Map.to_list(waits)
      reply = {:ok, %{"key" => "%published=.sha256"}}
      {:noreply, settled} = Timeline.handle_info({tag, reply}, waiting)
      settled
    end

    test "a published vote lands in the payload before any reload" do
      {:ok, client} = FakeClient.start_link(nil)

      st = %{
        client: client,
        self_id: "@me=.ed25519",
        follows: [],
        contact_keys: MapSet.new(),
        contact_edges: MapSet.new(),
        collapsed_contacts: %{by_group: %{}, rows: %{}},
        acc: [],
        messages: %{profiles: %{}},
        blob_rev: 0,
        status: :ok,
        gen: 0,
        reload_timer: nil,
        pending: %{},
        done_count: 0,
        profile_fetching?: false,
        publish_waits: %{}
      }

      vote = Timeline.vote_content("%t=.sha256", 1)
      st2 = publish_and_settle(st, vote)

      key = "%published=.sha256"
      assert [%{"key" => ^key} | _] = st2.acc
      assert st2.messages.my_likes == ["%t=.sha256"]
      assert st2.messages.like_counts == %{"%t=.sha256" => 1}
      assert st2.messages.likes_by == %{"%t=.sha256" => ["@me=.ed25519"]}
    end

    # A publish waits for the engine's own word, not for a clock: the
    # answer settles it into the window and goes to the page, however late.
    test "an engine answer settles the publish and answers the page" do
      {:ok, client} = FakeClient.start_link(nil)
      content = Timeline.vote_content("%t=.sha256", 1)
      tag = make_ref()
      tid = make_ref()
      timer = Process.send_after(self(), :never, 60_000)

      st =
        %{
          client: client,
          self_id: "@me=.ed25519",
          follows: [],
          contact_keys: MapSet.new(),
          contact_edges: MapSet.new(),
          collapsed_contacts: %{by_group: %{}, rows: %{}},
          acc: [],
          messages: %{profiles: %{}},
          blob_rev: 0,
          status: :ok,
          gen: 0,
          reload_timer: nil,
          pending: %{},
          done_count: 0,
          profile_fetching?: false,
          publish_waits: %{tag => {content, {self(), tid}, timer}}
        }

      {:noreply, st2} =
        Timeline.handle_info({tag, {:ok, %{"key" => "%late=.sha256"}}}, st)

      assert st2.publish_waits == %{}
      assert [%{"key" => "%late=.sha256"} | _] = st2.acc
      assert st2.messages.my_likes == ["%t=.sha256"]
      assert_receive {^tid, {:ok, "%late=.sha256"}}
    end

    test "a store that never answers is told apart from a failed reply" do
      {:ok, client} = FakeClient.start_link(nil)
      content = Timeline.vote_content("%t=.sha256", 1)
      tag = make_ref()
      tid = make_ref()
      timer = Process.send_after(self(), :never, 60_000)

      st = %{
        client: client,
        self_id: "@me=.ed25519",
        follows: [],
        contact_keys: MapSet.new(),
        contact_edges: MapSet.new(),
        collapsed_contacts: %{by_group: %{}, rows: %{}},
        acc: [],
        messages: %{profiles: %{}},
        blob_rev: 0,
        status: :ok,
        gen: 0,
        reload_timer: nil,
        pending: %{},
        done_count: 0,
        profile_fetching?: false,
        publish_waits: %{tag => {content, {self(), tid}, timer}}
      }

      {:noreply, st2} = Timeline.handle_info({:publish_overdue, tag}, st)

      assert st2.publish_waits == %{}
      assert_receive {^tid, {:error, :timeout}}
    end

    # An answer nobody asked for is not a publish: the page's caller is
    # gone, and the message it named was already settled.
    test "an answer with no waiting publish is left alone" do
      {:ok, client} = FakeClient.start_link(nil)
      st = %{client: client, acc: [], publish_waits: %{}}

      {:noreply, ^st} = Timeline.handle_info({make_ref(), {:ok, %{"key" => "%x="}}}, st)
    end

    # Contact rows are built from the store-wide drain's collapse, not the
    # window — a follow published now would otherwise wait out the
    # drain's next pass (up to 13 minutes, and only while a tab is
    # open) before its row exists at all.
    test "a published follow lands in the contact collapse before any drain" do
      {:ok, client} = FakeClient.start_link(nil)

      st = %{
        client: client,
        self_id: "@me=.ed25519",
        follows: [],
        suggestions: [%{"id" => "@ktorn=.ed25519", "followers" => 7}],
        active: %{},
        contact_keys: MapSet.new(),
        contact_edges: MapSet.new(),
        collapsed_contacts: %{by_group: %{}, rows: %{}},
        acc: [],
        messages: %{profiles: %{}},
        blob_rev: 0,
        status: :ok,
        gen: 0,
        reload_timer: nil,
        pending: %{},
        done_count: 0,
        profile_fetching?: false,
        publish_waits: %{}
      }

      follow = Timeline.contact_content("@ktorn=.ed25519", true)
      st2 = publish_and_settle(st, follow)
      key = "%published=.sha256"
      # The collapse holds the row now, not on the drain's next pass.
      assert %{rows: %{{"@me=.ed25519", :followed} => [%{contacts: ["@ktorn=.ed25519"]}]}} =
               st2.collapsed_contacts

      # And so does the relationship itself: follows is what the payload
      # carries and what the next reload opens feeds from, so a press
      # that left it to the engine's delta would show the reader the
      # state they just undid and hold the feed back with it.
      assert st2.follows == ["@ktorn=.ed25519"]

      # The rail goes with it: the feed just followed is the last row
      # "Whom to follow" should be offering, and both the stored set and
      # the payload this finalize just built say so without waiting out
      # the network poll.
      assert st2.suggestions == []
      assert st2.messages.suggestions == []

      # And the payload carries the row.
      assert Enum.any?(st2.messages.feed, fn row ->
               row.kind == :contact and row.contact_action == :followed and
                 row.followed == ["@ktorn=.ed25519"]
             end)

      # The envelope is filed as known, so the drain's later delivery of
      # the same message folds nothing twice.
      assert MapSet.member?(st2.contact_keys, key)
      assert MapSet.member?(st2.contact_edges, {"@me=.ed25519", "@ktorn=.ed25519"})
    end

    # The same fold, the other edges. A block retracts the follow with
    # it — that is what the reader asked for — and an unblock is its own
    # direction: reading it as a follow would claim the relationship the
    # press just refused.
    test "a published block and unfollow fold into follows and blocked" do
      {:ok, client} = FakeClient.start_link(nil)
      peer = "@ktorn=.ed25519"

      st = %{
        client: client,
        self_id: "@me=.ed25519",
        follows: [peer],
        blocked: [],
        suggestions: [%{"id" => peer, "followers" => 7}],
        active: %{},
        contact_keys: MapSet.new(),
        contact_edges: MapSet.new(),
        collapsed_contacts: %{by_group: %{}, rows: %{}},
        acc: [],
        messages: %{profiles: %{}},
        blob_rev: 0,
        status: :ok,
        gen: 0,
        reload_timer: nil,
        pending: %{},
        done_count: 0,
        profile_fetching?: false,
        publish_waits: %{}
      }

      st2 = publish_and_settle(st, Timeline.block_content(peer, true))

      assert st2.follows == []
      assert st2.blocked == [peer]
      # A blocked feed is off the rail for the same reason a followed
      # one is: it is not a suggestion the reader still needs.
      assert st2.suggestions == []

      st3 = publish_and_settle(st2, Timeline.block_content(peer, false))

      assert st3.blocked == []
      assert st3.follows == []

      st4 = publish_and_settle(st, Timeline.contact_content(peer, false))

      assert st4.follows == []
      assert st4.blocked == []
    end
  end

  describe "reload retry" do
    test "a reload request while streams are in flight comes back shortly" do
      st = %{
        gen: 3,
        reload_timer: nil,
        active: %{self() => make_ref()},
        pending: %{make_ref() => :feed},
        status: :ok,
        follows: ["@a=.ed25519"],
        client: self()
      }

      {:noreply, st2} = Timeline.handle_info({:reload, 3}, st)

      assert st2.reload_timer != nil
      # not the heartbeat — the short retry
      assert_receive {:reload, 3}, 1_500
    end
  end

  describe "boot recovery" do
    test "a stalled boot re-opens the window on the heartbeat" do
      {:ok, client} = FakeClient.start_link(nil)

      st = %{
        status: :loading,
        contacts_primed?: true,
        client: client,
        self_id: "@me=.ed25519",
        follows: ["@a=.ed25519"],
        pending: %{},
        acc: [],
        done_count: 0,
        gen: 2,
        reload_timer: nil,
        active: %{self() => make_ref()},
        contact_ref: nil,
        contact_keys: MapSet.new(),
        contact_edges: MapSet.new(),
        collapsed_contacts: %{by_group: %{}, rows: %{}},
        contact_buf: [],
        about_ref: nil,
        about_ids: MapSet.new(),
        drain_client: nil,
        last_drain_at: nil,
        messages: %{messages: []}
      }

      {:noreply, st2} = Timeline.handle_info({:reload, 2}, st)

      assert map_size(st2.pending) > 0
      assert st2.acc == []
      assert st2.reload_timer != nil
    end

    test "a boot that never primed contacts re-dials instead" do
      st = %{
        status: :loading,
        contacts_primed?: false,
        client: self(),
        pending: %{},
        abandoned: MapSet.new(),
        gen: 5,
        reload_timer: nil,
        active: %{self() => make_ref()},
        contacts_ref: nil,
        blob_ls_ref: nil
      }

      {:noreply, st2} = Timeline.handle_info({:reload, 5}, st)

      assert st2.status == :connecting
      assert st2.contacts_primed? == false
      assert_receive :connect, 4_000
    end
  end

  describe "ensure_profiles" do
    defp ensure_state(overrides) do
      Map.merge(
        %{
          client: nil,
          profile_fetching?: false,
          profile_wants: MapSet.new(),
          messages: %{profiles: %{"@known=.ed25519" => %{name: "Known"}}}
        },
        Map.new(overrides)
      )
    end

    test "parks unknown ids and leaves profiled and malformed ones alone" do
      {:noreply, st} =
        Timeline.handle_cast(
          {:ensure_profiles, ["@known=.ed25519", "@fresh=.ed25519", "not-a-feed"]},
          ensure_state([])
        )

      assert st.profile_wants == MapSet.new(["@fresh=.ed25519"])
    end

    test "unions with wants already parked; no client means no worker" do
      {:noreply, st} =
        Timeline.handle_cast({:ensure_profiles, ["@one=.ed25519"]}, ensure_state([]))

      {:noreply, st} = Timeline.handle_cast({:ensure_profiles, ["@two=.ed25519"]}, st)

      assert st.profile_wants == MapSet.new(["@one=.ed25519", "@two=.ed25519"])
      assert st.profile_fetching? == false
    end

    # The connection is linked, so its death usually arrives as an EXIT — but
    # a want that lands on a client that is already dead must not wait for an
    # EXIT that has been and gone: no fetch would ever run and the page would
    # show a short id for a feed this node could name.
    test "a want on a dead connection asks for a new one" do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}, 1_000

      state =
        Map.merge(ensure_state([]), %{
          status: :ok,
          client: dead,
          active: %{},
          pending: %{},
          abandoned: MapSet.new(),
          contacts_ref: nil,
          contacts_primed?: false,
          blob_ls_ref: nil,
          latest_ref: nil
        })

      {:noreply, st} = Timeline.handle_cast({:ensure_profiles, ["@fresh=.ed25519"]}, state)

      assert st.status == :connecting
      assert st.client == nil
      assert st.profile_wants == MapSet.new(["@fresh=.ed25519"])
    end
  end

  describe "root_row" do
    test "stores recent replies newest-first so the template's reverse reads chronologically" do
      root = msg("@a=.ed25519", "%root=.sha256", 1_000, %{"type" => "post", "text" => "hi"})
      old = msg("@a=.ed25519", "%old=.sha256", 2_000, %{"type" => "post", "text" => "one"})
      mid = msg("@b=.ed25519", "%mid=.sha256", 3_000, %{"type" => "post", "text" => "two"})
      new = msg("@c=.ed25519", "%new=.sha256", 4_000, %{"type" => "post", "text" => "three"})

      # the engine returns the newest few OLDEST FIRST
      item = %{
        "key" => root["key"],
        "value" => root["value"],
        "timestamp" => 1_000,
        "totalReplies" => 3,
        "latestReplies" => [old, mid, new]
      }

      row = Timeline.root_row(item, nil, false)

      assert Enum.map(row.recent, & &1["key"]) == ["%new=.sha256", "%mid=.sha256", "%old=.sha256"]
      assert row.replies == 3
      # activity follows the newest reply, not the root's own time
      assert row.activity == 4_000
    end

    test "a thread the mentions feed returned is marked even when its root names no one" do
      root =
        msg("@a=.ed25519", "%root=.sha256", 1_000, %{
          "type" => "post",
          "text" => "a plain root; the mention is a reply"
        })

      item = %{
        "key" => root["key"],
        "value" => root["value"],
        "timestamp" => 1_000,
        "totalReplies" => 4
      }

      row = Timeline.root_row(item, "@me=.ed25519", false, nil, true)
      assert row.mentioned?
    end

    test "caps recent at the newest three" do
      root = msg("@a=.ed25519", "%root=.sha256", 1_000, %{"type" => "post", "text" => "hi"})

      replies =
        for {n, ts} <- [{1, 2_000}, {2, 3_000}, {3, 4_000}, {4, 5_000}],
            do: msg("@a=.ed25519", "%r#{n}=.sha256", ts, %{"type" => "post", "text" => "r"})

      item = %{
        "key" => root["key"],
        "value" => root["value"],
        "timestamp" => 1_000,
        "totalReplies" => 4,
        "latestReplies" => replies
      }

      row = Timeline.root_row(item, nil, false)

      assert Enum.map(row.recent, & &1["key"]) == ["%r4=.sha256", "%r3=.sha256", "%r2=.sha256"]
    end
  end

  # Answers Client.call/4 from a canned %{"gossip.peers" => reply}
  # table; anything absent replies with a method-not-found error, the
  # way an engine predating that RPC would.
  defmodule NetworkClient do
    @moduledoc false
    use GenServer

    def start(table) do
      {:ok, pid} = GenServer.start_link(__MODULE__, table)
      pid
    end

    @impl true
    def init(table), do: {:ok, table}

    @impl true
    def handle_call({:call, name, _args}, _from, table) do
      {:reply, Map.get(table, Enum.join(name, "."), {:error, :methodnotfound}), table}
    end
  end

  describe "network report" do
    test "a gossip.peers report rides in whole, with the address book merged" do
      known = [%{"address" => "net:host:1~shs:key", "source" => "pub"}]

      client =
        NetworkClient.start(%{
          "gossip.peers" =>
            {:ok,
             %{
               "enabled" => true,
               "cap" => 30,
               "connections" => ["@a=.ed25519"],
               "lanCandidates" => 2,
               "autoconnectCandidates" => 5,
               "dialTry" => [%{"addr" => "net:host:1~shs:key", "attempts" => 0}]
             }},
          "admin.peers.known" => {:ok, known}
        })

      assert report = Timeline.fetch_network(client)
      assert report["enabled"] == true
      assert report["cap"] == 30
      assert report["connections"] == ["@a=.ed25519"]
      assert report["lanCandidates"] == 2
      assert report["knownPeers"] == known
      refute Map.has_key?(report, "partial")
    end

    test "the address book sorts connected first, then recency, then address" do
      known = [
        %{"address" => "net:new.example:8008~shs:zeta", "stateChange" => 300},
        %{"address" => "net:live.example:8008~shs:alpha", "stateChange" => 100},
        %{"address" => "net:quiet.example:8008~shs:mid"},
        %{"address" => "net:old.example:8008~shs:beta", "stateChange" => 200}
      ]

      client =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => ["@alpha.ed25519"]}},
          "admin.peers.known" => {:ok, known}
        })

      assert report = Timeline.fetch_network(client)

      # A live session outranks any timestamp: the book itself only
      # carries `stateChange` (epoch ms), so liveness is the report's
      # own connections list, matched against the id behind the
      # address. Under that, most recent state change first — and the
      # alphabet breaks the tie so the order is stable.
      assert Enum.map(report["knownPeers"], & &1["address"]) == [
               "net:live.example:8008~shs:alpha",
               "net:new.example:8008~shs:zeta",
               "net:old.example:8008~shs:beta",
               "net:quiet.example:8008~shs:mid"
             ]
    end

    test "a cached address we reached joins the live report" do
      known = [%{"address" => "net:live.example:8008~shs:alpha", "stateChange" => 100}]

      meta = %{
        "net:live.example:8008~shs:alpha" => %{"last_seen_at" => 999},
        "net:cached.example:8008~shs:beta" => %{
          "last_seen_at" => 500,
          "source" => "pub",
          "last_connected_at" => 400
        },
        "net:bare.example:8008~shs:gamma" => %{}
      }

      client =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => []}},
          "admin.peers.known" => {:ok, known}
        })

      report = Timeline.fetch_network(client, meta)

      refute report["seeded"]
      assert report["peer_meta"] == meta

      # The engine's row wins; a cached address we talked to joins.
      assert report["knownPeers"] == [
               %{
                 "address" => "net:cached.example:8008~shs:beta",
                 "last_seen_at" => 500,
                 "source" => "pub",
                 "last_connected_at" => 400
               },
               %{"address" => "net:live.example:8008~shs:alpha", "stateChange" => 100}
             ]
    end

    test "an address the engine dropped and we never reached stays out" do
      known = [%{"address" => "net:live.example:8008~shs:alpha"}]

      meta = %{
        "net:9ithub.com:8008~shs:gone" => %{"last_seen_at" => 500, "source" => "pub"},
        "net:9ithub.com:8008~shs:orphan" => %{},
        "net:live.example:8008~shs:alpha" => %{"last_seen_at" => 999}
      }

      client =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => []}},
          "admin.peers.known" => {:ok, known}
        })

      report = Timeline.fetch_network(client, meta)

      assert Enum.map(report["knownPeers"], & &1["address"]) == [
               "net:live.example:8008~shs:alpha"
             ]
    end

    test "no gossip.peers: the report assembles from the admin namespace" do
      client =
        NetworkClient.start(%{
          "admin.dialer.status" => {:ok, %{"enabled" => false}},
          "admin.peers.connected" => {:ok, [%{"id" => "@x=.ed25519"}, %{"id" => 42}]},
          "admin.peers.known" => {:ok, [%{"address" => "net:host:2~shs:key"}]}
        })

      assert report = Timeline.fetch_network(client)
      assert report["enabled"] == false
      assert report["connections"] == ["@x=.ed25519"]
      assert report["knownPeers"] == [%{"address" => "net:host:2~shs:key"}]
      assert report["dialTry"] == []
      assert report["partial"] == true
      refute Map.has_key?(report, "cap")
      refute Map.has_key?(report, "lanCandidates")
    end

    test "a manifest without gossip.peers is never asked for it, and the report is whole" do
      client =
        NetworkClient.start(%{
          "manifest" =>
            {:ok,
             %{
               "gossip" => %{"ping" => "async"},
               "admin" => %{
                 "dialer" => %{"status" => "async"},
                 "peers" => %{"connected" => "async", "known" => "async"}
               }
             }},
          # An answer here would show up as a connection: the call must not
          # go out at all.
          "gossip.peers" => {:ok, %{"enabled" => true, "connections" => ["@wrong=.ed25519"]}},
          "admin.dialer.status" => {:ok, %{"enabled" => true}},
          "admin.peers.connected" => {:ok, [%{"id" => "@x=.ed25519"}]},
          "admin.peers.known" => {:ok, [%{"address" => "net:host:2~shs:key"}]}
        })

      report = Timeline.fetch_network(client)

      assert report["connections"] == ["@x=.ed25519"]
      assert report["enabled"] == true
      assert report["knownPeers"] == [%{"address" => "net:host:2~shs:key"}]
      refute Map.has_key?(report, "partial")
    end

    test "a manifest that lists gossip.peers keeps using it" do
      client =
        NetworkClient.start(%{
          "manifest" => {:ok, %{"gossip" => %{"peers" => "async"}}},
          "gossip.peers" => {:ok, %{"enabled" => true, "cap" => 30, "connections" => []}},
          "admin.peers.known" => {:ok, []}
        })

      report = Timeline.fetch_network(client)

      assert report["cap"] == 30
      refute Map.has_key?(report, "partial")
    end

    test "a method the manifest leaves out is not called" do
      client =
        NetworkClient.start(%{
          "manifest" => {:ok, %{"admin" => %{"peers" => %{"connected" => "async"}}}},
          "admin.dialer.status" => {:ok, %{"enabled" => true}},
          "admin.peers.connected" => {:ok, [%{"id" => "@x=.ed25519"}]}
        })

      report = Timeline.fetch_network(client)

      assert report["connections"] == ["@x=.ed25519"]
      refute Map.has_key?(report, "enabled")
      refute Map.has_key?(report, "partial")
    end

    test "the fallback tolerates a half-answer: dialer only" do
      client = NetworkClient.start(%{"admin.dialer.status" => {:ok, %{"enabled" => true}}})

      assert report = Timeline.fetch_network(client)
      assert report["enabled"] == true
      assert report["connections"] == []
      assert report["knownPeers"] == []
      assert report["partial"] == true
    end

    test "the fallback tolerates a half-answer: connected only" do
      client =
        NetworkClient.start(%{
          "admin.dialer.status" => {:ok, %{}},
          "admin.peers.connected" => {:ok, [%{"id" => "@y=.ed25519"}]}
        })

      assert report = Timeline.fetch_network(client)
      assert report["connections"] == ["@y=.ed25519"]
      refute Map.has_key?(report, "enabled")
      assert report["partial"] == true
    end

    test "an engine that answers nothing falls back to the peer cache" do
      report = Timeline.fetch_network(NetworkClient.start(%{}))

      assert report["seeded"]
      refute Map.has_key?(report, "enabled")
      assert report["connections"] == []
      assert report["dialTry"] == []
    end

    test "the seeded report carries only the peers we reached, newest first" do
      now = System.system_time(:millisecond)

      meta = %{
        "net:old.example:8008~shs:@old.ed25519" => %{"last_connected_at" => now - 10_000},
        "net:new.example:8008~shs:@new.ed25519" => %{"last_activity_at" => now},
        "net:seen.example:8008~shs:@seen.ed25519" => %{"last_seen_at" => now, "source" => "pub"},
        "@feed.ed25519" => %{"last_activity_at" => now}
      }

      report = Timeline.fetch_network(NetworkClient.start(%{}), meta)

      # The announced address and the feed-id entry are the same two the
      # live report leaves out.
      assert [
               %{"address" => "net:new.example:8008~shs:@new.ed25519"},
               %{"address" => "net:old.example:8008~shs:@old.ed25519"}
             ] = report["knownPeers"]

      # The reach times ride along under the same map the live report
      # uses, so the constellation reads them off the seeded report too.
      assert report["peer_meta"] == %{
               "net:new.example:8008~shs:@new.ed25519" => %{"last_activity_at" => now},
               "net:old.example:8008~shs:@old.ed25519" => %{"last_connected_at" => now - 10_000}
             }
    end

    test "gossip answers but the address book fails: knownPeers goes empty" do
      client = NetworkClient.start(%{"gossip.peers" => {:ok, %{"connections" => []}}})

      assert report = Timeline.fetch_network(client)
      assert report["knownPeers"] == []
    end

    test "no client (or a dead one) is the seeded report, not nothing" do
      assert %{"seeded" => true} = Timeline.fetch_network(nil)

      pid = NetworkClient.start(%{})
      :ok = GenServer.stop(pid)
      assert %{"seeded" => true} = Timeline.fetch_network(pid)
    end
  end

  # The constellation's "reached" ring draws a peer whose last handshake
  # worked but has no open session — the ring a connected peer falls to
  # when it drops. That ring reads recency off the peer's *address*
  # (`net:…~shs:…`), but a live session used to be filed only under the
  # peer's feed id — a key none of those readers consult. So the moment a
  # connected peer left the live ring it vanished from the sky entirely
  # instead of falling outward to "reached". A session must be remembered
  # under the address too.
  describe "a connected peer remembers its address, so it falls to 'reached' when it drops" do
    defp net_poll_state(client, opts) do
      %{
        gen: 1,
        network_timer: nil,
        network: Keyword.get(opts, :network),
        client: client,
        peer_meta: Keyword.get(opts, :peer_meta, %{}),
        net_dirty: false,
        messages: %{contacts: [], profiles: %{}, blob_rev: 0},
        status: :ok,
        suggestions: [],
        follows: [],
        blocked: [],
        active: %{},
        last_net_at: nil,
        last_gossip_at: nil
      }
    end

    test "a live session is filed under the peer's address as well as its feed id" do
      feed = "@peer=.ed25519"
      addr = "net:host.example:8008~shs:peer="

      client =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => [feed]}},
          "admin.peers.known" => {:ok, [%{"address" => addr, "source" => "pub"}]}
        })

      {:noreply, state} =
        Timeline.handle_info({:network, 1}, net_poll_state(client, []))

      meta = state.peer_meta

      # The feed-id entry still carries the session, as it always did…
      assert HighWire.PeersMeta.get(meta, feed)["last_connected_at"]

      # …and now so does the address, which is the key the reached ring
      # actually reads. Without it, `reached_at/1` was 0 and the peer
      # fell off the map the instant it disconnected.
      m = HighWire.PeersMeta.get(meta, addr)
      assert m["last_connected_at"]
      assert m["last_activity_at"]
    end

    test "a peer reached over several addresses files the session under each" do
      feed = "@multi=.ed25519"
      lan = "net:192.168.1.9:8008~shs:multi="
      wan = "net:pub.example.org:8008~shs:multi="

      client =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => [feed]}},
          "admin.peers.known" => {:ok, [%{"address" => lan}, %{"address" => wan}]}
        })

      {:noreply, state} = Timeline.handle_info({:network, 1}, net_poll_state(client, []))

      # Whichever address the ladder happens to draw is the one carrying
      # the recency, so the peer stays visible on every route it is known
      # by.
      assert HighWire.PeersMeta.get(state.peer_meta, lan)["last_connected_at"]
      assert HighWire.PeersMeta.get(state.peer_meta, wan)["last_connected_at"]
    end

    test "an address the engine lists but we never reached is not remembered" do
      listed = "net:listed.example:8008~shs:keep="

      client =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => []}},
          "admin.peers.known" => {:ok, [%{"address" => listed, "source" => "pub"}]}
        })

      {:noreply, state} = Timeline.handle_info({:network, 1}, net_poll_state(client, []))

      # The engine's book is the engine's to keep. The cache gains an
      # entry only from a session or a dial outcome, so the addresses the
      # book lists and we never reached cannot pile up there.
      refute Map.has_key?(state.peer_meta, listed)
    end

    test "a later poll with the peer gone leaves the address recency standing" do
      feed = "@drop=.ed25519"
      addr = "net:gone.example:8008~shs:drop="

      up =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => [feed]}},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      {:noreply, state} = Timeline.handle_info({:network, 1}, net_poll_state(up, []))
      connected_at = HighWire.PeersMeta.get(state.peer_meta, addr)["last_connected_at"]
      assert connected_at

      # The peer drops. Nothing in the disconnect path clears the
      # address's session time, so the reached ring still has a recent
      # handshake to draw rather than an empty sky.
      down =
        NetworkClient.start(%{
          "gossip.peers" => {:ok, %{"connections" => []}},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      {:noreply, state} =
        Timeline.handle_info({:network, 1}, %{state | client: down, gen: 1})

      assert HighWire.PeersMeta.get(state.peer_meta, addr)["last_connected_at"] ==
               connected_at
    end
  end

  describe "network dial outcomes accumulate into peer meta" do
    test "records failed dials without clearing a past success" do
      addr = "net:dead.example:8008~shs:@dead.ed25519"

      client =
        NetworkClient.start(%{
          "gossip.peers" =>
            {:ok,
             %{
               "enabled" => true,
               "connections" => [],
               "dialTry" => [
                 %{"addr" => addr, "attempts" => 5, "lastOk" => 0, "lastTry" => 1_000}
               ]
             }},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      report = Timeline.fetch_network(client, %{})

      assert [%{"address" => ^addr}] = report["knownPeers"]
      assert meta = report["peer_meta"]
      m = HighWire.PeersMeta.get(meta, addr)
      assert m["dial_attempts"] == 5
      # no success ever → dial_ok_at may be missing or 0; do not set a false max
      assert (m["dial_ok_at"] || 0) == 0
    end

    test "remembers a past success when failures accumulate later" do
      addr = "net:flap.example:8008~shs:@flap.ed25519"
      ok_at = 2_000

      client =
        NetworkClient.start(%{
          "gossip.peers" =>
            {:ok,
             %{
               "enabled" => true,
               "connections" => [],
               "dialTry" => [
                 %{"addr" => addr, "attempts" => 7, "lastOk" => ok_at, "lastTry" => 5_000}
               ]
             }},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      report = Timeline.fetch_network(client, %{})

      m = HighWire.PeersMeta.get(report["peer_meta"], addr)
      assert m["dial_attempts"] == 7
      assert m["dial_ok_at"] == ok_at
    end

    test "keeps the highest success timestamp seen" do
      addr = "net:recovered.example:8008~shs:@rec.ed25519"

      # First observation: a flapper that once succeeded a while ago.
      client1 =
        NetworkClient.start(%{
          "gossip.peers" =>
            {:ok,
             %{
               "enabled" => true,
               "connections" => [],
               "dialTry" => [
                 %{"addr" => addr, "attempts" => 3, "lastOk" => 1_000, "lastTry" => 1_500}
               ]
             }},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      report1 = Timeline.fetch_network(client1, %{})
      meta1 = report1["peer_meta"]

      # Later observation: a later success — max must be kept.
      client2 =
        NetworkClient.start(%{
          "gossip.peers" =>
            {:ok,
             %{
               "enabled" => true,
               "connections" => [],
               "dialTry" => [
                 %{"addr" => addr, "attempts" => 0, "lastOk" => 9_000, "lastTry" => 9_000}
               ]
             }},
          "admin.peers.known" => {:ok, [%{"address" => addr}]}
        })

      report2 = Timeline.fetch_network(client2, meta1)

      m = HighWire.PeersMeta.get(report2["peer_meta"], addr)
      assert m["dial_attempts"] == 0
      assert m["dial_ok_at"] == 9_000
    end
  end
end
