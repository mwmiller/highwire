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
