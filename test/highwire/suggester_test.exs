defmodule HighWire.SuggesterTest do
  use ExUnit.Case, async: false

  alias HighWire.Suggester

  @me "@me=.ed25519"
  @a "@aaa=.ed25519"
  @b "@bbb=.ed25519"
  @xxx "@xxx=.ed25519"

  defp tmp_cache_path do
    dir = Path.join(System.tmp_dir!(), "suggester-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    Path.join(dir, "suggestions.json")
  end

  defp follow(from, to, following \\ true) do
    %{
      "key" => "c-#{from}-#{to}-#{following}",
      "value" => %{
        "author" => from,
        "content" => %{"type" => "contact", "contact" => to, "following" => following}
      }
    }
  end

  defp candidates(count), do: for(i <- 1..count, do: "@f#{i}=.ed25519")

  defp endorsements(ids), do: Enum.map(ids, &follow(@xxx, &1))

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries <= 0 -> false
      true -> Process.sleep(5) && wait_until(fun, tries - 1)
    end
  end

  defp start(cache, opts \\ []) do
    start_supervised!(
      {Suggester, Keyword.merge([name: :test_suggester, cache_path: cache], opts)}
    )
  end

  describe "the persisted cache" do
    test "loads the persisted cache at startup, dropping rows with no id" do
      cache = tmp_cache_path()

      File.write!(
        cache,
        Jason.encode!([
          %{"id" => "@saved=.ed25519", "followers" => 5},
          %{"followers" => 3}
        ])
      )

      start(cache)

      assert Suggester.get_suggestions(:test_suggester) == [
               %{"id" => "@saved=.ed25519", "followers" => 5}
             ]
    end

    test "keeps the persisted rows on screen while the first ranking runs" do
      cache = tmp_cache_path()
      saved = [%{"id" => "@saved=.ed25519", "followers" => 5}]
      File.write!(cache, Jason.encode!(saved))
      start(cache)

      contacts = [follow(@xxx, @a)]
      Suggester.cast_inputs(contacts, [@me, @xxx], @me, nil, MapSet.new(), :test_suggester)

      assert wait_until(fn -> :sys.get_state(:test_suggester).task_ref == nil end)
      assert Suggester.get_suggestions(:test_suggester) == saved

      # A changed snapshot serves its new rows as usual.
      Suggester.cast_inputs(
        contacts,
        [@me, @xxx],
        @me,
        MapSet.new([@a]),
        MapSet.new(),
        :test_suggester
      )

      assert wait_until(fn ->
               Suggester.get_suggestions(:test_suggester) == [
                 %{"id" => @a, "followers" => 1}
               ]
             end)
    end

    test "ranks handed inputs and writes the result to the disk cache" do
      cache = tmp_cache_path()
      start(cache)

      assert Suggester.get_suggestions(:test_suggester) == []

      # @xxx (whom we follow) endorses @a; @b has no endorsement.
      contacts = [follow(@xxx, @a), follow(@xxx, @b, false)]
      Suggester.cast_inputs(contacts, [@me, @xxx], @me, nil, MapSet.new(), :test_suggester)

      assert wait_until(fn -> Suggester.get_suggestions(:test_suggester) != [] end)

      assert Suggester.get_suggestions(:test_suggester) == [
               %{"id" => @a, "followers" => 1}
             ]

      assert wait_until(fn -> File.exists?(cache) end)
      assert {:ok, [%{"id" => @a}]} = cache |> File.read!() |> Jason.decode()
    end
  end

  describe "re-ranking" do
    test "regenerates only when the inputs change" do
      cache = tmp_cache_path()
      start(cache)

      Suggester.cast_inputs(
        [follow(@xxx, @a)],
        [@me, @xxx],
        @me,
        nil,
        MapSet.new(),
        :test_suggester
      )

      assert wait_until(fn ->
               Suggester.get_suggestions(:test_suggester) == [
                 %{"id" => @a, "followers" => 1}
               ]
             end)

      # Following @b removes @b's endorsement weight only if we no longer
      # follow @xxx; here we instead start following @a itself, so @a is no
      # longer a candidate.
      Suggester.cast_inputs(
        [follow(@xxx, @a)],
        [@me, @xxx, @a],
        @me,
        nil,
        MapSet.new(),
        :test_suggester
      )

      assert wait_until(fn -> Suggester.get_suggestions(:test_suggester) == [] end)

      # A brand-new graph surfaces a fresh candidate.
      Suggester.cast_inputs([follow(@a, @b)], [@me, @a], @me, nil, MapSet.new(), :test_suggester)

      assert wait_until(fn ->
               Suggester.get_suggestions(:test_suggester) == [
                 %{"id" => @b, "followers" => 1}
               ]
             end)
    end

    test "the store's about set narrows the rail, and a new set re-ranks" do
      cache = tmp_cache_path()
      start(cache)

      contacts = [follow(@xxx, @a), follow(@xxx, @b)]

      Suggester.cast_inputs(contacts, [@me, @xxx], @me, nil, MapSet.new(), :test_suggester)
      assert wait_until(fn -> length(Suggester.get_suggestions(:test_suggester)) == 2 end)

      # The about pass lands: only @b survives the filter — and the new
      # snapshot re-ranks even though the graph itself did not move.
      Suggester.cast_inputs(
        contacts,
        [@me, @xxx],
        @me,
        MapSet.new([@b]),
        MapSet.new(),
        :test_suggester
      )

      assert wait_until(fn ->
               Suggester.get_suggestions(:test_suggester) == [%{"id" => @b, "followers" => 1}]
             end)
    end
  end

  describe "the background ranking" do
    test "refresh serves the reserved set, then a freshly ranked pair" do
      cache = tmp_cache_path()
      start(cache)

      candidates = candidates(9)
      contacts = endorsements(candidates)
      inputs = {contacts, [@me, @xxx], @me, nil, MapSet.new()}

      # Pin the queue: a real draw would make the test wait for two random
      # five-of-nine sets to differ, which they need not.
      reserved = [%{"id" => "@reserved=.ed25519", "followers" => 1}]
      first = [%{"id" => "@first=.ed25519", "followers" => 1}]

      :sys.replace_state(:test_suggester, fn st ->
        %{st | rows: first, ready: [reserved], ranked: inputs}
      end)

      # Reads are pure — the reserved set does not rotate in on its own.
      assert Suggester.get_suggestions(:test_suggester) == first

      # The first refresh swaps the reserve in without waiting on the
      # ranking it kicks behind it, and the refill does not disturb the
      # set the reader is now looking at.
      assert :ok = Suggester.refresh(:test_suggester)
      assert wait_until(fn -> Suggester.get_suggestions(:test_suggester) == reserved end)
      assert wait_until(fn -> :sys.get_state(:test_suggester).task_ref == nil end)
      assert Suggester.get_suggestions(:test_suggester) == reserved

      # The queue is dry now, so the next refresh starts a ranking and
      # serves its first set; the second joins the reserve.
      :sys.replace_state(:test_suggester, fn st -> %{st | rows: first, ready: []} end)
      assert :ok = Suggester.refresh(:test_suggester)

      assert wait_until(fn -> length(Suggester.get_suggestions(:test_suggester)) == 5 end)

      served = Suggester.get_suggestions(:test_suggester)
      assert Enum.uniq_by(served, & &1["id"]) |> length() == 5
      assert Enum.all?(served, &(&1["id"] in candidates))
      assert length(:sys.get_state(:test_suggester).ready) == 1
    end

    test "a refresh before the first inputs is served by the first ranking" do
      cache = tmp_cache_path()
      saved = [%{"id" => "@saved=.ed25519", "followers" => 5}]
      File.write!(cache, Jason.encode!(saved))
      start(cache)

      assert :ok = Suggester.refresh(:test_suggester)

      Suggester.cast_inputs(
        [follow(@xxx, @a)],
        [@me, @xxx],
        @me,
        nil,
        MapSet.new(),
        :test_suggester
      )

      assert wait_until(fn ->
               Suggester.get_suggestions(:test_suggester) == [%{"id" => @a, "followers" => 1}]
             end)
    end

    test "a refresh saves the served reserve to disk at once" do
      cache = tmp_cache_path()
      start(cache)

      reserved = [%{"id" => "@reserved=.ed25519", "followers" => 1}]
      first = [%{"id" => "@first=.ed25519", "followers" => 1}]

      # No ranked inputs, so the refill behind the swap has no task to run
      # and cannot overwrite the cache before this test reads it.
      :sys.replace_state(:test_suggester, fn st ->
        %{st | rows: first, ready: [reserved], ranked: nil}
      end)

      assert :ok = Suggester.refresh(:test_suggester)
      assert Suggester.get_suggestions(:test_suggester) == reserved
      assert {:ok, ^reserved} = cache |> File.read!() |> Jason.decode()
    end

    test "the prefetched reserve does not grow without bound" do
      cache = tmp_cache_path()
      start(cache)

      candidates = candidates(9)
      contacts = endorsements(candidates)

      # Every snapshot that differs from the last ranks again, and a
      # ranking that needs no serve appends its spare set to the reserve.
      # Nothing consumes it here (a refresh is what does), so without a cap
      # it would grow for as long as the app runs.
      for i <- 1..6 do
        Suggester.cast_inputs(
          contacts,
          [@me, @xxx],
          @me,
          MapSet.new(["@k#{i}=.ed25519"]),
          MapSet.new(),
          :test_suggester
        )

        assert wait_until(fn ->
                 st = :sys.get_state(:test_suggester)
                 st.task_ref == nil and st.pending == nil
               end)
      end

      assert length(:sys.get_state(:test_suggester).ready) <= 2
    end

    test "a block in the snapshot re-ranks and the rail keeps its full set" do
      cache = tmp_cache_path()
      start(cache)

      # Six candidates behind one follower; the ranking draws five. Blocking
      # one of the drawn feeds must still yield five rows — the block is
      # applied before the pool is cut, so a fresh candidate takes the slot
      # instead of the rail coming up a row short.
      candidates = candidates(6)
      contacts = endorsements(candidates)
      blocked = hd(candidates)

      Suggester.cast_inputs(contacts, [@me, @xxx], @me, nil, MapSet.new(), :test_suggester)
      assert wait_until(fn -> length(Suggester.get_suggestions(:test_suggester)) == 5 end)

      # Pin the pre-block rail to a set that holds the blocked feed: the
      # draw may or may not have shown it, and the wait below must not
      # pass before the re-rank lands.
      pinned = Enum.map(Enum.take(candidates, 5), &%{"id" => &1, "followers" => 1})
      :sys.replace_state(:test_suggester, fn st -> %{st | rows: pinned} end)
      assert blocked in Enum.map(pinned, & &1["id"])

      # A block also retracts the follow, so the blocked feed leaves the
      # follow list as well as joining the block set.
      Suggester.cast_inputs(
        contacts,
        [@me, @xxx],
        @me,
        nil,
        MapSet.new([blocked]),
        :test_suggester
      )

      assert wait_until(fn ->
               ids = Enum.map(Suggester.get_suggestions(:test_suggester), & &1["id"])
               length(ids) == 5 and blocked not in ids
             end)

      assert Enum.uniq_by(Suggester.get_suggestions(:test_suggester), & &1["id"]) |> length() == 5
    end

    test "a ranking that dies while a refresh is owed is retried, not dropped" do
      cache = tmp_cache_path()
      start(cache, retry_ms: 20)

      contacts = [follow(@xxx, @a)]
      Suggester.cast_inputs(contacts, [@me, @xxx], @me, nil, MapSet.new(), :test_suggester)
      assert wait_until(fn -> Suggester.get_suggestions(:test_suggester) != [] end)

      # The moment a failed ranking leaves behind: no task, a refresh
      # still owed. New inputs only arrive by cast, so if this debt is not
      # retried the click is never served. A stand-in ref keeps the case
      # deterministic (the previous ranking has already landed).
      ref = make_ref()
      :sys.replace_state(:test_suggester, fn st -> %{st | task_ref: ref, wants_serve: true} end)

      send(:test_suggester, {:DOWN, ref, :process, self(), :boom})

      assert wait_until(fn -> :sys.get_state(:test_suggester).wants_serve == false end)
    end
  end
end
