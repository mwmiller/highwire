defmodule HighWireWeb.BlobWantsOnceTest do
  use HighWireWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias HighWire.Blob
  alias HighWire.Timeline

  @alice "@vkdMlsuBgzzo5eLS3LZLdqnBpZ26OauJOMIq9gQ2E7E=.ed25519"

  test "a post view asks for a missing blob once across repeated loads", %{conn: conn} do
    timeline = Process.whereis(Timeline)
    key = "%blob-once=.sha256"
    ref = Blob.ref("view-wants-once")

    root = post_msg(key, @alice, "[the page](#{ref})")
    {:ok, view, _html} = live(conn, "/post/" <> Base.url_encode64(key, padding: false))
    seed(view, root: root)

    assert asks_for(timeline, ref, fn ->
             for _ <- 1..2 do
               send(view.pid, :retry_thread)
               :sys.get_state(view.pid)
             end
           end) == 1
  end

  test "a profile view asks for a missing blob once across repeated broadcasts", %{conn: conn} do
    timeline = Process.whereis(Timeline)
    ref = Blob.ref("profile-wants-once")

    {:ok, view, _html} = live(conn, "/profile?id=" <> URI.encode_www_form(@alice))

    seed(view, messages: [post_msg("%profile-blob=.sha256", @alice, "[the page](#{ref})")])

    assert asks_for(timeline, ref, fn ->
             for _ <- 1..2 do
               send(view.pid, {Timeline, :updated, %{}})
               :sys.get_state(view.pid)
             end
           end) == 1
  end

  test "a timeline cursor view asks for a missing blob once across repeated pages", %{
    conn: conn
  } do
    timeline = Process.whereis(Timeline)
    ref = Blob.ref("cursor-wants-once")

    msg = post_msg("%cursor-blob=.sha256", @alice, "[the page](#{ref})")

    page = %{
      rows: Timeline.build_feed([msg], nil, %{}),
      resume: 42,
      more: true
    }

    {:ok, view, _html} = live(conn, "/")

    assert asks_for(timeline, ref, fn ->
             for _ <- 1..2 do
               send(view.pid, {:page_loaded, :public, nil, page})
               :sys.get_state(view.pid)
             end
           end) == 1
  end

  # Trace the casts Timeline receives, so the count is the asks the views
  # really sent, not a view-internal set.
  defp asks_for(timeline, ref, fun) do
    :erlang.trace(timeline, true, [:receive])

    try do
      fun.()
      # The views have handled their messages, so their casts are in
      # Timeline's mailbox. Wait for Timeline to process them all.
      :sys.get_state(timeline)
      count_wants(timeline, ref)
    after
      :erlang.trace(timeline, false, [])
    end
  end

  defp count_wants(timeline, ref, count \\ 0) do
    receive do
      {:trace, ^timeline, :receive, {:"$gen_cast", {:want_blobs, refs}}} ->
        count = if ref in refs, do: count + 1, else: count
        count_wants(timeline, ref, count)

      {:trace, ^timeline, :receive, _other} ->
        count_wants(timeline, ref, count)
    after
      0 -> count
    end
  end

  defp post_msg(key, author, text) do
    %{
      "key" => key,
      "value" => %{
        "author" => author,
        "timestamp" => 1_700_000_000_000,
        "content" => %{"type" => "post", "text" => text}
      }
    }
  end

  # Engine off under test, so the views mount without rows. Put values on
  # their assigns and mark them changed for the next render.
  defp seed(view, values) do
    :sys.replace_state(view.pid, fn state ->
      socket = state.socket
      assigns = socket.assigns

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
  end
end
