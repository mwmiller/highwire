defmodule HighWire.TimelineCacheTest do
  use ExUnit.Case, async: true

  alias HighWire.TimelineCache

  @payload %{
    feed: [%{"key" => "%feed=.sha256", "kind" => :post}],
    messages: [%{"key" => "%message=.sha256", "author" => "@me=.ed25519"}],
    profiles: %{"@me=.ed25519" => %{name: "Me", image: nil}},
    self_id: "@me=.ed25519"
  }

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "highwire-timeline-cache-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, path: Path.join(dir, "timeline.cache")}
  end

  test "a saved payload reads back", %{path: path} do
    assert :ok = TimelineCache.save(@payload, path)
    assert TimelineCache.load(path) == @payload
  end

  test "nothing saved reads as nothing", %{path: path} do
    assert TimelineCache.load(path) == nil
  end

  test "a file that is not a payload reads as nothing", %{path: path} do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "not a payload")
    assert TimelineCache.load(path) == nil
  end

  test "a payload from another shape is ignored", %{path: path} do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary({0, @payload}))
    assert TimelineCache.load(path) == nil
  end

  test "private rows and messages are left out of the cache", %{path: path} do
    payload = %{
      feed: [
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
      ],
      messages: [
        %{
          "key" => "%secret=.sha256",
          "value" => %{"private" => true, "content" => %{"type" => "post"}}
        },
        %{"key" => "%public=.sha256", "value" => %{"content" => %{"type" => "post"}}}
      ]
    }

    assert :ok = TimelineCache.save(payload, path)
    cached = TimelineCache.load(path)

    assert Enum.map(cached.feed, & &1.msg["key"]) == ["%public=.sha256"]
    assert Enum.map(cached.messages, & &1["key"]) == ["%public=.sha256"]
  end

  test "a map without a feed and messages is not saved", %{path: path} do
    assert :ok = TimelineCache.save(%{self_id: "@me=.ed25519"}, path)
    refute File.exists?(path)
  end
end
