defmodule HighWire.ContactsTest do
  use ExUnit.Case, async: false

  alias HighWire.Contacts
  alias HighWire.SSB.Profile

  defp ids(n), do: for(i <- 1..n, do: "@feed#{i}=.ed25519")

  defp start, do: start_supervised!({Contacts, name: :test_contacts})

  describe "starting up" do
    test "starts with nothing to show" do
      start()
      assert Contacts.get_contacts(:test_contacts) == []
    end
  end

  describe "the draw" do
    test "draws at most seven distinct candidates" do
      start()
      candidates = ids(20)

      Contacts.cast_contacts(candidates, :test_contacts)
      drawn = Contacts.get_contacts(:test_contacts)

      assert length(drawn) == 7
      assert Enum.uniq(drawn) == drawn
      assert Enum.all?(drawn, &(&1 in candidates))
    end

    test "a list that already fits comes back whole" do
      start()
      candidates = ids(4)

      Contacts.cast_contacts(candidates, :test_contacts)

      assert Enum.sort(Contacts.get_contacts(:test_contacts)) == Enum.sort(candidates)
    end

    test "keeps the seeded draw while the candidate list is the same" do
      start()
      candidates = ids(20)
      saved = Enum.take(candidates, 3)

      Contacts.seed(candidates, saved, :test_contacts)
      assert Enum.sort(Contacts.get_contacts(:test_contacts)) == Enum.sort(saved)

      # The engine naming the same follow list does not redraw.
      Contacts.cast_contacts(candidates, :test_contacts)
      assert Enum.sort(Contacts.get_contacts(:test_contacts)) == Enum.sort(saved)

      others = for i <- 21..40, do: "@feed#{i}=.ed25519"
      Contacts.cast_contacts(others, :test_contacts)
      redrawn = Contacts.get_contacts(:test_contacts)

      assert length(redrawn) == 7
      assert Enum.all?(redrawn, &(&1 in others))
    end

    test "redraw takes a new draw from the same candidates and keeps it" do
      start()
      candidates = ids(20)
      saved = Enum.take(candidates, 7)

      Contacts.seed(candidates, saved, :test_contacts)
      drawn = Contacts.redraw(:test_contacts)

      assert length(drawn) == 7
      assert Enum.uniq(drawn) == drawn
      assert Enum.all?(drawn, &(&1 in candidates))

      # The same follow list offered again keeps the redrawn set.
      Contacts.cast_contacts(candidates, :test_contacts)
      assert Contacts.get_contacts(:test_contacts) == drawn
    end

    test "holds its draw until the candidate list changes" do
      start()
      candidates = ids(20)

      Contacts.cast_contacts(candidates, :test_contacts)
      first = Contacts.get_contacts(:test_contacts)

      # the same list offered again is not a new draw
      Contacts.cast_contacts(candidates, :test_contacts)
      assert Contacts.get_contacts(:test_contacts) == first

      # a changed follow list draws from the new candidates
      others = for i <- 21..40, do: "@feed#{i}=.ed25519"
      Contacts.cast_contacts(others, :test_contacts)
      redrawn = Contacts.get_contacts(:test_contacts)

      assert length(redrawn) == 7
      assert Enum.all?(redrawn, &(&1 in others))
    end
  end

  describe "ordering" do
    test "orders the draw by display alias, not feed id" do
      start()
      zed = "@zzz=.ed25519"
      amy = "@yyy=.ed25519"

      Profile.put_about(zed, %{"name" => "Zed"})
      Profile.put_about(amy, %{"name" => "Amy"})

      Contacts.cast_contacts([zed, amy], :test_contacts)

      assert Contacts.get_contacts(:test_contacts) == [amy, zed]
    end
  end
end
