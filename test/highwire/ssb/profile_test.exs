defmodule HighWire.SSB.ProfileTest do
  use ExUnit.Case, async: true

  alias HighWire.Avatar, as: Ident
  alias HighWire.SSB.Profile

  describe "the file" do
    test "a payload writes only the entries it changes" do
      id = "@profile-changed-#{:erlang.unique_integer([:positive])}.ed25519"

      Profile.put_all(%{id => %{image: "&first=.sha256"}})
      # Let the write-through cast land.
      :sys.get_state(Profile)
      assert [{^id, entry}] = :dets.lookup(:highwire_profiles, id)
      assert entry.image == "&first=.sha256"

      # Take the row out of the file behind the table's back: a payload
      # that carries the same image again must not write it back.
      :dets.delete(:highwire_profiles, id)
      Profile.put_all(%{id => %{image: "&first=.sha256"}})
      :sys.get_state(Profile)
      assert :dets.lookup(:highwire_profiles, id) == []

      # A new picture is a change, and goes through.
      Profile.put_all(%{id => %{image: "&second=.sha256"}})
      :sys.get_state(Profile)
      assert [{^id, entry}] = :dets.lookup(:highwire_profiles, id)
      assert entry.image == "&second=.sha256"
    end

    test "the feeds with an about are written through" do
      id = "@profile-about-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about_id(id)
      :sys.get_state(Profile)

      assert MapSet.member?(Profile.about_ids(), id)
      assert :dets.lookup(:highwire_profiles, {:about_id, id}) == [{{:about_id, id}, true}]
    end

    test "an about that says the same thing again is not written" do
      id = "@profile-same-about-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"name" => "Same"})
      :sys.get_state(Profile)
      :dets.delete(:highwire_profiles, id)

      :ok = Profile.put_about(id, %{"name" => "Same"})
      :sys.get_state(Profile)

      assert :dets.lookup(:highwire_profiles, id) == []
    end
  end

  describe "the avatar picture" do
    test "an about's image is the feed's own picture, ahead of the payload's" do
      id = "@profile-img-own-#{:erlang.unique_integer([:positive])}.ed25519"

      Profile.put_all(%{id => %{image: "&payload=.sha256"}})
      :ok = Profile.put_about(id, %{"image" => "&own=.sha256"}, :own)

      assert Profile.image(id) == "&own=.sha256"

      # The payload is still the floor: it does not carry the about's
      # picture, but the about's picture stands over what it does carry.
      Profile.put_all(%{id => %{image: "&newer-payload=.sha256"}})
      assert Profile.image(id) == "&own=.sha256"
    end

    test "our alias picture stands ahead of the feed's own, in either order" do
      late = "@profile-img-late-#{:erlang.unique_integer([:positive])}.ed25519"
      early = "@profile-img-early-#{:erlang.unique_integer([:positive])}.ed25519"

      # The feed sets its picture after we alias it.
      :ok = Profile.put_about(late, %{"image" => "&ours=.sha256"}, :ours)
      :ok = Profile.put_about(late, %{"image" => "&theirs=.sha256"}, :own)
      assert Profile.image(late) == "&ours=.sha256"

      # …and before: the order the messages arrived in does not decide.
      :ok = Profile.put_about(early, %{"image" => "&theirs=.sha256"}, :own)
      :ok = Profile.put_about(early, %{"image" => "&ours=.sha256"}, :ours)
      assert Profile.image(early) == "&ours=.sha256"
    end

    test "taking our alias picture back falls to the feed's own" do
      id = "@profile-img-clear-#{:erlang.unique_integer([:positive])}.ed25519"

      Profile.put_all(%{id => %{image: "&payload=.sha256"}})
      :ok = Profile.put_about(id, %{"image" => "&theirs=.sha256"}, :own)
      :ok = Profile.put_about(id, %{"image" => "&ours=.sha256"}, :ours)
      assert Profile.image(id) == "&ours=.sha256"

      # "" is the take-back: our slot clears and the feed's own picture
      # stands again.
      :ok = Profile.put_about(id, %{"image" => ""}, :ours)
      assert Profile.image(id) == "&theirs=.sha256"

      # With no picture on either side the payload's is the floor.
      :ok = Profile.put_about(id, %{"image" => ""}, :own)
      assert Profile.image(id) == "&payload=.sha256"
    end

    test "a picture reads as a bare ref or an Excon message link" do
      bare = "@profile-img-bare-#{:erlang.unique_integer([:positive])}.ed25519"
      link = "@profile-img-link-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(bare, %{"image" => "&bare=.sha256"}, :ours)
      assert Profile.image(bare) == "&bare=.sha256"

      # The shape the protocol carries it in — %{"link" => &…} — reads
      # the same ref.
      :ok = Profile.put_about(link, %{"image" => %{"link" => "&linked=.sha256"}}, :ours)
      assert Profile.image(link) == "&linked=.sha256"
    end

    test "an about carrying no picture leaves it alone" do
      id = "@profile-img-none-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"image" => "&ours=.sha256"}, :ours)

      # A later about that only revises the bio must not take the
      # picture away with it.
      :ok = Profile.put_about(id, %{"description" => "a new bio"}, :ours)

      assert Profile.image(id) == "&ours=.sha256"
      assert Profile.get(id).description == "a new bio"
    end

    test "a payload merge carries the picture slots along" do
      id = "@profile-img-merge-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"image" => "&ours=.sha256"}, :ours)
      Profile.put_all(%{id => %{image: "&payload=.sha256"}})

      # The alias still stands: the payload merge wrote the floor, not
      # the alias's slot.
      assert Profile.image(id) == "&ours=.sha256"

      # …and the take-back still falls through after the merge.
      :ok = Profile.put_about(id, %{"image" => ""}, :ours)
      assert Profile.image(id) == "&payload=.sha256"
    end
  end

  describe "the read model" do
    test "stores the payload's image, and takes the name from an about" do
      id = "@profile-case-#{:erlang.unique_integer([:positive])}.ed25519"

      assert Profile.get(id) == nil
      assert Profile.image(id) == nil

      :ok = Profile.put_all(%{id => %{name: "dtBy", image: "&img=.sha256"}})

      # The engine's name is not the feed's own word for itself, so the
      # payload writes only the image.
      assert Profile.get(id) == %{name: nil, image: "&img=.sha256", description: nil}
      assert Profile.image(id) == "&img=.sha256"
      assert Profile.display_name(id) == Ident.short_id(id)

      :ok = Profile.put_about(id, %{"name" => "dtBy"})
      assert Profile.display_name(id) == "dtBy"

      # take/1 answers for the ids it knows and drops the rest, so a
      # caller's profiles map never carries a nil entry.
      assert Profile.take([id, "@unresolved00.ed25519"]) == %{
               id => %{name: "dtBy", image: "&img=.sha256", description: nil}
             }
    end

    test "a later payload replaces the image and leaves the about's name alone" do
      id = "@profile-merge-#{:erlang.unique_integer([:positive])}.ed25519"

      Profile.put_all(%{id => %{name: "engine one", image: "&first=.sha256"}})
      Profile.put_about(id, %{"name" => "own name"})

      Profile.put_all(%{id => %{name: "engine two", image: "&second=.sha256"}})

      assert Profile.get(id) == %{name: "own name", image: "&second=.sha256", description: nil}
      assert Profile.display_name(id) == "own name"

      # A present nil image still wins: the feed's avatar went away.
      Profile.put_all(%{id => %{name: "engine three", image: nil}})
      assert Profile.get(id) == %{name: "own name", image: nil, description: nil}
    end

    test "an about message owns the name and folds in the bio" do
      id = "@profile-about-#{:erlang.unique_integer([:positive])}.ed25519"

      Profile.put_all(%{id => %{image: "&img=.sha256"}})
      :ok = Profile.put_about(id, %{"name" => "after", "description" => "nasty, brutish, short"})

      assert Profile.get(id) == %{
               name: "after",
               image: "&img=.sha256",
               description: "nasty, brutish, short"
             }

      # An about that carries only a bio leaves the name alone.
      :ok = Profile.put_about(id, %{"description" => "still short"})

      assert Profile.get(id) == %{
               name: "after",
               image: "&img=.sha256",
               description: "still short"
             }

      # A newer about that does carry a name revises it.
      :ok = Profile.put_about(id, %{"name" => "afterwards"})
      assert Profile.display_name(id) == "afterwards"
    end

    test "with_names lays the about's name over a payload's image map" do
      named = "@profile-named-#{:erlang.unique_integer([:positive])}.ed25519"
      unnamed = "@profile-unnamed-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(named, %{"name" => "Own Name"})

      payload = %{
        named => %{name: "Third party's label", image: "&a=.sha256"},
        unnamed => %{name: "Another label", image: "&b=.sha256"}
      }

      assert Profile.with_names(payload) == %{
               named => %{name: "Own Name", image: "&a=.sha256"},
               unnamed => %{name: nil, image: "&b=.sha256"}
             }
    end

    test "an about names a feed no payload has described yet" do
      id = "@profile-about-new-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"name" => "fresh", "description" => "hi"})

      assert Profile.get(id) == %{name: "fresh", image: nil, description: "hi"}
      assert Profile.display_name(id) == "fresh"
    end

    test "an unresolved feed shows the short id — what its followers see" do
      id = "@stranger00.ed25519"

      assert Profile.take([id]) == %{}
      assert Profile.image(id) == nil
      assert Profile.display_name(id) == Ident.short_id(id)
    end

    test "the blob revision rides alongside for avatar cache busting" do
      previous = Profile.rev()
      on_exit(fn -> if is_integer(previous), do: Profile.put_rev(previous) end)

      :ok = Profile.put_rev(7)
      assert Profile.rev() == 7
    end
  end

  describe "our alias against the feed's own word" do
    test "ours stands over the feed's later name, in either arrival order" do
      late = "@profile-late-#{:erlang.unique_integer([:positive])}.ed25519"
      early = "@profile-early-#{:erlang.unique_integer([:positive])}.ed25519"

      # The feed names itself after we alias it.
      :ok = Profile.put_about(late, %{"name" => "Our alias"}, :ours)
      :ok = Profile.put_about(late, %{"name" => "Their word"}, :own)
      assert Profile.display_name(late) == "Our alias"

      # …and before: the order the messages arrived in does not decide.
      :ok = Profile.put_about(early, %{"name" => "Their word"}, :own)
      :ok = Profile.put_about(early, %{"name" => "Our alias"}, :ours)
      assert Profile.display_name(early) == "Our alias"
    end

    test "taking our alias back falls to the feed's own name" do
      id = "@profile-clear-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"name" => "Their word"}, :own)
      :ok = Profile.put_about(id, %{"name" => "Our alias"}, :ours)
      assert Profile.get(id).name == "Our alias"

      # "" is the take-back: our slot clears and the feed's own name
      # stands again.
      :ok = Profile.put_about(id, %{"name" => ""}, :ours)
      assert Profile.get(id).name == "Their word"

      # With no name on either side the feed wears its short id.
      :ok = Profile.put_about(id, %{"name" => ""}, :own)
      assert Profile.get(id).name == nil
      assert Profile.display_name(id) == Ident.short_id(id)
    end

    test "the bio answers the same way" do
      id = "@profile-bio-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"description" => "their bio"}, :own)
      :ok = Profile.put_about(id, %{"description" => "our note"}, :ours)
      assert Profile.get(id).description == "our note"

      :ok = Profile.put_about(id, %{"description" => ""}, :ours)
      assert Profile.get(id).description == "their bio"
    end

    test "an about that carries no field writes nothing" do
      id = "#{:erlang.unique_integer([:positive])}"
      :ok = Profile.put_about(id, %{"name" => "Our alias"}, :ours)

      :ok = Profile.put_about(id, %{"image" => "&x=.sha256"}, :ours)

      assert Profile.get(id).name == "Our alias"
    end

    test "a payload merge carries both name slots along" do
      id = "@profile-merge2-#{:erlang.unique_integer([:positive])}.ed25519"

      :ok = Profile.put_about(id, %{"name" => "Their word"}, :own)
      :ok = Profile.put_about(id, %{"name" => "Our alias"}, :ours)

      Profile.put_all(%{id => %{name: "engine name", image: "&two=.sha256"}})

      assert Profile.get(id) == %{name: "Our alias", image: "&two=.sha256", description: nil}

      # And the take-back still falls through after the merge — the
      # merge kept the feed's word in its own slot.
      :ok = Profile.put_about(id, %{"name" => ""}, :ours)
      assert Profile.get(id).name == "Their word"
    end
  end
end
