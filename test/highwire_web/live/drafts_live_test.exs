defmodule HighWireWeb.DraftsLiveTest do
  @moduledoc """
  What the reader typed is still in the box when they come back to it.
  """

  # Not async: the cases turn the draft store on for their own length,
  # and it is shared by every page.
  use HighWireWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias HighWire.Drafts
  alias HighWire.Timeline

  @me "@me=.ed25519"

  setup do
    previous = Application.get_env(:highwire, :drafts)
    Application.put_env(:highwire, :drafts, enabled: true)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:highwire, :drafts, previous),
        else: Application.delete_env(:highwire, :drafts)

      File.rm_rf(Path.dirname(Drafts.path(@me)))
    end)

    :ok
  end

  test "the feed composer comes back with the draft in it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    _html = notify(view, @me)

    _html = render_change(view, "compose-draft", %{"body" => "half a thought"})
    assert Drafts.get(@me, Drafts.compose_key())["body"] == "half a thought"

    {:ok, again, _html} = live(conn, "/")
    assert notify(again, @me) =~ "half a thought"
  end

  test "publishing clears the draft it sent", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    notify(view, @me)
    _html = render_change(view, "compose-draft", %{"body" => "a thought"})

    # The publish itself cannot reach an engine here; the answer is the
    # page's own, exactly as the engine's would be.
    send(view.pid, {:publish_done, false, {:ok, "%sent=.sha256"}})
    _html = render(view)

    assert Drafts.get(@me, Drafts.compose_key()) == nil
  end

  test "a reply clears its draft, and the box's late echo does not refill it", %{conn: conn} do
    key = "%reply-clear=.sha256"
    {:ok, view, _html} = live(conn, "/post/" <> Base.url_encode64(key, padding: false))

    seed_thread(view, key)
    _html = render_change(view, "reply-draft", %{"body" => "the answer"})
    assert Drafts.get(@me, Drafts.reply_key(key))["body"] == "the answer"

    # The publish itself cannot reach an engine here; the answer is the
    # page's own, exactly as the engine's would be.
    send(view.pid, {:reply_done, {:ok, "%sent-reply=.sha256"}})
    html = render(view)

    assert Drafts.get(@me, Drafts.reply_key(key)) == nil
    refute html =~ "the answer"

    # The reply answer reloads the thread. The engine is off here, so its
    # empty snapshot clears the identity seed_thread supplied; put back the
    # state a live engine keeps for the next typing.
    seed_thread(view, key)

    # The change event the press's blur leaves behind lands after that
    # answer, still carrying the text that was just sent.
    html = render_change(view, "reply-draft", %{"body" => "the answer"})

    assert Drafts.get(@me, Drafts.reply_key(key)) == nil
    refute html =~ "the answer"

    # The guard is spent on that one echo: the same words typed again are
    # a new draft.
    render_change(view, "reply-draft", %{"body" => "the answer"})
    assert Drafts.get(@me, Drafts.reply_key(key))["body"] == "the answer"
  end

  test "a reply the debounce did not reach is sent, and its echo is still dropped", %{
    conn: conn
  } do
    key = "%reply-posted=.sha256"
    {:ok, view, _html} = live(conn, "/post/" <> Base.url_encode64(key, padding: false))

    seed_thread(view, key)
    # The box and the form's post hold the last keystroke; the debounced
    # draft still holds the older text.
    render_change(view, "reply-draft", %{"body" => "the ans"})

    html = view |> form("#reply-form", %{"body" => "the answer"}) |> render_submit()
    assert html =~ "Replying…"

    send(view.pid, {:reply_done, {:ok, "%sent-posted=.sha256"}})
    html = render(view)

    assert Drafts.get(@me, Drafts.reply_key(key)) == nil
    refute html =~ "the answer"
    seed_thread(view, key)

    # The late echo carries the posted text, and is still recognised as
    # the words just sent rather than written back as a draft.
    html = render_change(view, "reply-draft", %{"body" => "the answer"})

    assert Drafts.get(@me, Drafts.reply_key(key)) == nil
    refute html =~ "the answer"
  end

  # Engine off under test, so the post mounts with nothing on screen.
  # Seed the root the reply box answers and the identity its draft
  # belongs to, recording the old values so the next render diffs.
  defp seed_thread(view, key) do
    root = %{
      "key" => key,
      "value" => %{
        "author" => @me,
        "timestamp" => 1_700_000_000_000,
        "content" => %{"type" => "post", "text" => "the post"}
      }
    }

    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      assigns = socket.assigns
      values = [root: root, replies: [], not_found: false, self_id: @me, status: :ok]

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
    render(view)
  end

  defp notify(view, self_id) do
    payload = %{
      feed: [],
      messages: [],
      like_counts: %{},
      likes_by: %{},
      my_likes: [],
      index: %{},
      follows: [],
      self_id: self_id,
      profiles: %{},
      suggestions: [],
      contacts: []
    }

    send(view.pid, {Timeline, :updated, payload})
    _ = render_click(view, "expand", %{"key" => "__notify__"})
    render(view)
  end
end
