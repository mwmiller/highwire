defmodule HighWireWeb.MessageText do
  @moduledoc """
  What a message said, when it said nothing.

  SSB messages are typed: a contact edit, a like, a channel toggle, a
  profile patch — most carry no body text at all. Rendered literally,
  those arrive on screen as a bare message key and a blank where the
  words should be. This module turns the payload into one plain sentence
  the reader can act on, resolved through the same
  `HighWire.Avatar.display_name/2` every other page uses so a feed is
  called the same thing everywhere.

  Every view asks here, so a block reads identically in the timeline,
  the thread page, and anywhere else messages are listed.
  """

  alias HighWire.Avatar, as: Ident

  @doc """
  One sentence describing `msg`'s content, written without its author —
  the UI already names them. `ctx` is a row context (carrying `:profiles`
  and optionally the key→author `:index`) or the bare id→profile map.
  """
  @spec describe(map(), map()) :: binary()
  def describe(msg, ctx \\ %{}) do
    case content(msg) do
      c when map_size(c) == 0 -> "sent a private message"
      %{"type" => type} = c when is_binary(type) -> typed_label(type, c, msg, ctx)
      _ -> "sent a message"
    end
  end

  @doc """
  One sentence for a spate of messages of the same family.

  The timeline folds such a run into one row, so the row says the kind
  repeated without claiming a count the reader cannot check.
  """
  @spec describe_spate(map()) :: binary()
  def describe_spate(msg) do
    case content(msg) do
      %{"type" => type} when is_binary(type) ->
        "sent some #{humanize_type(type_family(type))} messages"

      _ ->
        "sent some messages"
    end
  end

  @doc """
  One sentence for a run of channel toggles: the direction they went and the
  channels it is given. The view decides how many of them to name; a toggle
  that names no channel reads as the generic toggle sentence, the same way a
  lone one does.
  """
  @spec describe_channels(:subscribed | :unsubscribed | :toggled, [binary()]) :: binary()
  def describe_channels(action, channels) when is_list(channels) do
    case {action, channels} do
      {direction, [_ | _]} when direction in [:subscribed, :unsubscribed] ->
        "#{channel_verb(direction == :subscribed)} #{Enum.map_join(channels, ", ", &"##{&1}")}"

      _ ->
        "toggled a channel subscription"
    end
  end

  @doc """
  The kind a message belongs to, named as a reader names it: the family
  its protocol type sits under — `movieclub` for `movieclub/new`.

  A reader who does not implement the protocol gains nothing from the
  sub-type. Two movieclub messages are two movieclub messages whether
  one adds a film and the other a review, so the sentence and the fold
  both work from the family.
  """
  @spec type_family(binary()) :: binary() | nil
  def type_family(type) when is_binary(type), do: type |> String.split("/", parts: 2) |> hd()
  def type_family(_type), do: nil

  @doc """
  Every message key `describe/2` may look up through the ctx's `:index`
  for `msg` — the targets its sentence can name.

  One definition, so the payload's index and the sentences it feeds
  cannot drift: the index is built over these keys, and these are
  exactly the keys the labels read. A new label that resolves a key
  adds its field here, or the two sides diverge silently and the
  sentence degrades to its general phrase.
  """
  @spec target_keys(map()) :: [binary()]
  def target_keys(msg) do
    case content(msg) do
      %{"type" => "vote"} = c -> keep_key(HighWire.Timeline.vote_link(c))
      %{"type" => "about"} = c -> keep_key(c["about"])
      %{"type" => "post-edit"} = c -> keep_key(edit_target(c))
      _ -> []
    end
  end

  @doc """
  The content fields a message of `type` must keep for its sentence to
  resolve its target — the fields `target_keys/1` reads, grouped by the
  shapes the wire carries.

  The payload's search projection trims each event message to a handful
  of fields; this is the list that keeps a projected message resolvable.
  Deriving it from the same place the sentences read means a projection
  can never strip a key the index was built to answer.
  """
  @spec target_fields(binary()) :: [binary()]
  def target_fields("vote"), do: ~w(link vote)
  def target_fields("about"), do: ~w(about)
  def target_fields("post-edit"), do: ~w(revisionRoot revisionBranch root)
  def target_fields(_type), do: []

  # The post an edit revises. Both label and index read the same fields in
  # the same order, so an edit the sentence can name is an edit the index
  # was built for.
  defp edit_target(c), do: c["revisionRoot"] || c["revisionBranch"] || c["root"]

  defp keep_key(key) when is_binary(key), do: [key]
  defp keep_key(_), do: []

  @doc """
  A contact edit split into its parts — `{verb, feed_id, name}` — or nil
  when the message is not one.

  `verb` is the direction word ("blocked", "followed", "unfollowed",
  "unblocked"), `feed_id` is the feed the edit names, and `name` is the
  name the edit itself carried (patchwork's about-name), or nil. Views that can link a
  feed render the target as a chip through this, so a reader can look the
  feed over and block or follow it for themselves; `describe/2` builds its
  sentence from the very same parts.
  """
  @spec contact_edit(map()) :: {binary(), binary(), binary() | nil} | nil
  def contact_edit(msg) do
    case content(msg) do
      %{"type" => "contact", "contact" => id} = c when is_binary(id) ->
        {contact_verb(c), id, carried_name(c)}

      _ ->
        nil
    end
  end

  # Types this module gives a sentence of their own. Anything else falls
  # back to the generic phrase. The Timeline reads this to decide which
  # events are opaque enough to fold into one row: a labelled type names
  # its subject (a pub host, a channel, a profile), so two of them are two
  # facts, while two unknown events in one sitting are one line.
  @labelled_types ~w(contact about channel pub room/alias post-edit vote post)

  @doc """
  Whether `type` has a sentence of its own in `describe/2` rather than the
  generic "sent a … message" fallback.
  """
  @spec labelled_type?(binary()) :: boolean()
  def labelled_type?(type) when is_binary(type), do: type in @labelled_types
  def labelled_type?(_type), do: false

  # Every type carries its own payload, so name the specific thing
  # rather than echoing the raw protocol type at the reader.
  defp typed_label("contact", c, _msg, ctx), do: contact_label(c, ctx)
  defp typed_label("about", c, msg, ctx), do: about_label(c, msg, ctx)
  defp typed_label("channel", c, _msg, _ctx), do: channel_label(c)
  defp typed_label("pub", c, _msg, _ctx), do: pub_label(c)
  defp typed_label("room/alias", c, _msg, _ctx), do: alias_label(c)
  defp typed_label("post-edit", c, msg, ctx), do: edit_label(c, msg, ctx)
  defp typed_label("vote", c, _msg, ctx), do: vote_label(c, ctx)
  defp typed_label("post", c, _msg, _ctx), do: post_label(c)

  defp typed_label(type, _c, _msg, _ctx) do
    family = humanize_type(type_family(type))
    "sent #{article(family)} #{family} message"
  end

  # A contact edit is the reader's social ledger: which way the
  # relationship went, and with whom. The edit may also carry a name for
  # the target feed (patchwork's about-name), shown verbatim — the
  # profile store may never have seen that feed at all.
  defp contact_label(c, ctx) do
    verb = contact_verb(c)

    case c["contact"] do
      id when is_binary(id) -> "#{verb} #{carried_name(c) || Ident.display_name(id, ctx)}"
      _ -> "#{verb} someone"
    end
  end

  defp contact_verb(c) do
    cond do
      c["blocking"] == true -> "blocked"
      c["following"] == true -> "followed"
      c["following"] == false -> "unfollowed"
      c["blocking"] == false -> "unblocked"
      true -> "edited their contact list for"
    end
  end

  # The name a contact edit carries for its target — shown verbatim,
  # since the profile store may never have seen that feed.
  defp carried_name(%{"about" => %{"name" => name}}) when is_binary(name) and name != "",
    do: name

  defp carried_name(_c), do: nil

  # An about message sets a name/description for the feed it points at.
  # Resolve that feed to a display name when we can; fall back to the
  # generic phrase when the target isn't in the index.
  #
  # A definition of the author's own feed is the exception: the row
  # already names the author, so "Maya set Maya's display name" is not a
  # sentence. It reads as one about themselves, the same way an edit of
  # one's own post reads "edited their post".
  defp about_label(%{"about" => about} = c, msg, ctx) when is_binary(about) do
    whose =
      if about == author_of(msg) do
        "their"
      else
        "#{Ident.display_name(Map.get(index(ctx), about) || about, ctx)}'s"
      end

    cond do
      is_binary(c["name"]) -> "set #{whose} display name#{set_to(c["name"])}"
      is_binary(c["description"]) -> "wrote #{whose} bio"
      true -> "updated #{whose} profile"
    end
  end

  defp about_label(c, _msg, _ctx) do
    cond do
      Map.has_key?(c, "name") -> "set a display name#{set_to(c["name"])}"
      Map.has_key?(c, "description") -> "wrote a bio"
      true -> "updated a profile"
    end
  end

  # The name an about message carries, said as the thing the name was set
  # to. A message that carries no name of its own keeps the plain phrase.
  defp set_to(name) when is_binary(name) and name != "", do: " to #{name}"
  defp set_to(_name), do: ""

  # A like carries its target as a link. The row ctx maps message keys to
  # authors, so name the liker's target where it is known and keep the
  # protocol's own general phrase where it has scrolled past.
  defp vote_label(c, ctx) do
    case HighWire.Timeline.vote_link(c) do
      nil -> "liked a message"
      link -> vote_target_label(Map.get(index(ctx), link), ctx)
    end
  end

  defp vote_target_label(nil, _ctx), do: "liked a message"
  defp vote_target_label(author, ctx), do: "liked #{Ident.display_name(author, ctx)}'s message"

  defp pub_label(%{"address" => %{"host" => host}}) when is_binary(host),
    do: "announced the pub #{host}"

  defp pub_label(_), do: "announced a pub"

  defp alias_label(%{"alias" => alias} = c) when is_binary(alias) do
    room = if is_binary(c["room"]), do: " on #{c["room"]}", else: ""
    "registered the alias #{alias}#{room}"
  end

  defp alias_label(_), do: "registered a room alias"

  # Subscription toggles get a sentence of their own: "sent a channel
  # message" hid both the channel and which way the toggle went.
  defp channel_label(%{"channel" => channel, "subscribed" => subscribed})
       when is_binary(channel) and is_boolean(subscribed) do
    name = channel |> String.trim() |> String.trim_leading("#")

    if name == "" do
      "toggled a channel subscription"
    else
      "#{channel_verb(subscribed)} ##{name}"
    end
  end

  defp channel_label(_), do: "toggled a channel subscription"

  defp channel_verb(true), do: "subscribed to"
  defp channel_verb(false), do: "unsubscribed from"

  # A post-edit points at the post it revises via
  # revisionRoot/revisionBranch/root. Resolve that key to a name through
  # the index so the sentence reads as "edited their post" or "edited
  # <name>'s post" instead of naming the protocol type. `edit_target/1`
  # is the same read `target_keys/1` collects, so the index was built for
  # exactly the key this sentence resolves.
  defp edit_label(c, msg, ctx) do
    root = edit_target(c)
    author = author_of(msg)

    cond do
      is_nil(root) ->
        "edited a post"

      Map.get(index(ctx), root) == author ->
        "edited their post"

      target = Map.get(index(ctx), root) ->
        "edited #{Ident.display_name(target, ctx)}'s post"

      true ->
        "edited an older post"
    end
  end

  # A post with no body: name the channel when there is one — that is
  # the only thing the payload tells the reader about where it landed.
  defp post_label(%{"channel" => channel}) when is_binary(channel) do
    case channel |> String.trim() |> String.trim_leading("#") do
      "" -> "posted without any text"
      name -> "posted in ##{name}"
    end
  end

  defp post_label(_c), do: "posted without any text"

  # The last-resort fallback: strip protocol punctuation so an unknown
  # type reads as a phrase, not as "sent a room/alias message".
  defp humanize_type(type) do
    type
    |> String.replace(["/", "_", "-"], " ")
    |> String.downcase()
  end

  # English takes its article by sound, and the wire carries only the
  # letters, so the cases where the two disagree are named here: the
  # silent h ("an hour", "an honest…") and the words that open on a
  # consonant sound despite their letter — the "you" of "a user", the
  # "w" of "a one", the "y" of "a euro". Every other family is read
  # off its first letter, which is how the reader says it aloud.
  @silent_h ~w(hour honest honor honour heir)
  @consonant_sound ~w(one once uni use usu eu)

  defp article(family) do
    cond do
      String.starts_with?(family, @silent_h) -> "an"
      String.starts_with?(family, @consonant_sound) -> "a"
      String.starts_with?(family, ~w(a e i o u)) -> "an"
      true -> "a"
    end
  end

  defp index(%{index: index}) when is_map(index), do: index
  defp index(_ctx), do: %{}

  defp content(msg) do
    case msg do
      %{"value" => %{"content" => c}} when is_map(c) -> c
      _ -> %{}
    end
  end

  defp author_of(msg), do: msg["value"]["author"]
end
