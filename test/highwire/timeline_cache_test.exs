defmodule HighWire.TimelineCacheTest do
  use ExUnit.Case, async: true

  alias HighWire.TimelineCache

  @payload %{
    feed: [%{"key" => "%feed=.sha256", "kind" => :post}],
    messages: [%{"key" => "%message=.sha256", "author" => "@me=.ed25519"}],
    profiles: %{"@me=.ed25519" => %{name: "Me", image: nil}},
    like_counts: %{"%feed=.sha256" => 2},
    likes_by: %{"%feed=.sha256" => ["@me=.ed25519"]},
    index: %{"%feed=.sha256" => "@me=.ed25519"},
    blob_rev: 7,
    follows: ["@me=.ed25519"],
    contacts: ["@peer=.ed25519"],
    self_id: "@me=.ed25519"
  }

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "highwire-timeline-cache-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, path: Path.join(dir, "timeline.dets"), name: :timeline_cache_test}
  end

  test "the first screen reads back and the search corpus does not", %{path: path, name: name} do
    pid = start_cache(name, path)

    assert :ok = TimelineCache.save(@payload, name)

    cached = TimelineCache.load(name)

    assert cached.feed == @payload.feed
    assert cached.profiles == @payload.profiles
    assert cached.like_counts == @payload.like_counts
    assert cached.index == @payload.index
    # The image revision rides along, so a broadcast built from the first
    # screen carries one.
    assert cached.blob_rev == 7
    assert cached.self_id == @payload.self_id
    assert cached.follows == @payload.follows
    assert cached.contacts == @payload.contacts

    # Search reads its own index; the message corpus is not kept.
    refute Map.has_key?(cached, :messages)
    refute Map.has_key?(cached, :likes_by)

    GenServer.stop(pid)
  end

  test "nothing saved reads as nothing", %{path: path, name: name} do
    pid = start_cache(name, path)
    assert TimelineCache.load(name) == nil
    GenServer.stop(pid)
  end

  test "a cache that is not running answers nothing", %{name: name} do
    assert TimelineCache.load(name) == nil
  end

  test "a map without a feed is not saved", %{path: path, name: name} do
    pid = start_cache(name, path)

    assert :ok = TimelineCache.save(%{self_id: "@me=.ed25519"}, name)
    assert TimelineCache.load(name) == nil

    GenServer.stop(pid)
  end

  test "private rows are left out of the cache", %{path: path, name: name} do
    pid = start_cache(name, path)

    payload = %{
      @payload
      | feed: [
          %{
            kind: :post,
            msg: %{"key" => "%public=.sha256", "value" => %{"content" => %{"type" => "post"}}}
          },
          %{
            kind: :thread,
            msg: %{
              "key" => "%secret=.sha256",
              "value" => %{"private" => true, "content" => %{"type" => "post"}}
            },
            recent: []
          },
          %{
            kind: :thread,
            msg: %{"key" => "%mixed=.sha256", "value" => %{"content" => %{"type" => "post"}}},
            recent: [
              %{
                "key" => "%reply=.sha256",
                "value" => %{
                  "content" => %{"type" => "post", "recps" => ["@peer=.ed25519"]}
                }
              }
            ]
          }
        ]
    }

    assert :ok = TimelineCache.save(payload, name)

    assert Enum.map(TimelineCache.load(name).feed, & &1.msg["key"]) == ["%public=.sha256"]

    GenServer.stop(pid)
  end

  defp start_cache(name, path) do
    {:ok, pid} = TimelineCache.start_link(name: name, path: path)
    pid
  end
end
