defmodule HighWire.SearchQueryTest do
  use ExUnit.Case, async: true

  alias HighWire.SearchQuery

  defp match?(q, author, text, channel \\ nil),
    do: SearchQuery.match?(SearchQuery.parse(q), author, text, channel)

  test "a bare word matches post text and the author's id" do
    assert match?("garden", "@alice.ed25519", "a garden note")
    assert match?("alice", "@alice.ed25519", "unrelated")
    refute match?("garden", "@alice.ed25519", "a shed")
  end

  test "every word of a query must appear" do
    assert match?("garden tour", "@alice.ed25519", "the garden tour starts here")
    refute match?("garden tour", "@alice.ed25519", "a tour of the shed")
  end

  test "author: and from: match anywhere in the id, with @ or ~ and any case" do
    assert match?("author:@alice", "@alice.ed25519", "")
    assert match?("author:alice", "@alice.ed25519", "")
    assert match?("from:~alice", "@alice.ed25519", "")
    assert match?("author:ALICE", "@alice.ed25519", "")
    refute match?("author:alice", "@bob.ed25519", "")
  end

  test "the last author: wins" do
    assert match?("author:bob author:alice", "@alice.ed25519", "")
    refute match?("author:bob author:alice", "@bob.ed25519", "")
  end

  test "channel: compares the whole name, with # or / and any case" do
    assert match?("channel:#music", "@alice.ed25519", "", "/music")
    assert match?("channel:/MUSIC", "@alice.ed25519", "", "music")
    refute match?("channel:mus", "@alice.ed25519", "", "/music")
    refute match?("channel:music", "@alice.ed25519", "", nil)
  end

  test "a field the search does not know, or one with no value, is a word" do
    assert SearchQuery.parse("topic:#music").words == ["topic:#music"]
    assert SearchQuery.parse("author:").words == ["author:"]
    assert match?("topic:#music", "@alice.ed25519", "a post about topic:#music")
  end

  test "names answer a query a contact row is about" do
    assert SearchQuery.match_names?(SearchQuery.parse("bob"), ["@bob.ed25519"])
    refute SearchQuery.match_names?(SearchQuery.parse("bob"), ["@alice.ed25519"])
    refute SearchQuery.match_names?(SearchQuery.parse("channel:#music"), ["@bob.ed25519"])
  end
end
