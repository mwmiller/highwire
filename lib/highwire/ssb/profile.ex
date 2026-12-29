defmodule HighWire.SSB.Profile do
  @moduledoc """
  What followers see — each feed's display name and avatar image — as
  a small ETS read model beside the Timeline that resolves it.

  Every payload broadcast carries `%{id => %{name, image}}` for the
  feeds in that window, but a payload belongs to a moment: the next
  finalize evicts ids the window no longer covers, and the rail is a
  function component with no process to ask. So the Timeline shadows
  each payload here before it broadcasts, and entries only ever
  accumulate — the union of everything the engine has ever answered —
  which is the set the identity page needs to show its own feeds
  whether or not they still hold a window seat.

  The payload owns the image; an `about` owns the name and the bio. The
  engine resolves a name for every feed it can, but that answer may be a
  third party's label for the feed rather than the feed's own word for
  itself, so it is never applied here. A name is written only from an
  about message the feed itself (or we) published, which is why
  `put_all/1` leaves the name alone and `put_about/3` writes it.

  The feed's word for itself and ours about it live in separate slots,
  and a read answers with ours first. An alias this store published
  therefore applies no matter what the feed names itself later — the
  order the messages arrived in does not decide — and taking the alias
  back (an about carrying `""` for the field) falls to the feed's own
  name again.

  The avatar follows the same split, with the payload as the floor: the
  engine resolves a picture for every feed whose own about carries one,
  so `image` is that answer, and an `about` folds its picture into
  `own_image` (the feed's own word) or `ours_image` (our alias picture,
  the picture we show for them). A read answers with ours first, the
  feed's own about's second, the payload's last — so an avatar we set
  stands over whatever the payload says, and taking it back falls to the
  feed's picture again. An about carrying no picture leaves the slots
  alone; carrying `""` (or a null) clears them.

  A read degrades to nil: a feed whose own about has not been read has
  no name, and `HighWire.Avatar.display_name/2` then falls back to the
  short id — what that feed shows its followers anyway.
  """

  alias HighWire.Avatar, as: Ident

  use GenServer

  require Logger

  @table __MODULE__

  # The file the table is saved to, so a session starts with the names
  # and pictures the last one resolved instead of short ids while the
  # about drain walks the store again.
  @dets :highwire_profiles

  @type profile :: %{name: binary() | nil, image: binary() | nil, description: binary() | nil}
  @type profiles :: %{optional(binary()) => profile()}

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "The read model's file, under the app home."
  @spec store_path() :: String.t()
  def store_path, do: Path.join(HighWire.home_dir(), "profiles.dets")

  @impl true
  def init(opts) do
    _ = new_table()
    {:ok, %{persist: open_store(Keyword.get(opts, :path, store_path()))}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.persist, do: close_store()
    :ok
  end

  @impl true
  def handle_cast({:persist, rows}, state) do
    write_store(state, rows)
    {:noreply, state}
  end

  @impl true
  def handle_call(:create, _from, state) do
    {:reply, new_table(), state}
  end

  @doc """
  Make sure the table is up. The supervised process owns it, so a caller
  that finds it missing asks that process rather than making a table of
  its own: an entry written through a caller-owned table would disappear
  with that caller (a test case, or a Timeline restarted per case). Only
  when nothing supervises the module — a bare script, or a module loaded
  without the app — does the caller create the table itself. Writes also
  self-heal, so a read model whose table is gone rebuilds on the next
  payload.
  """
  @spec create() :: :ok
  def create do
    ensure_table()
    :ok
  end

  @doc """
  Store a payload's profile images (id → `%{name, image}`), merging over
  what is already known. Entries are never dropped — a later payload
  that no longer covers a feed must not take its image away from the
  pages still showing it.

  The name the payload carries is not written: it is whatever the
  engine's profile call resolved, which may be a third party's label.
  Names come from the about drain through `put_about/3`, in both name
  slots, which this merge carries along untouched.
  """
  @spec put_all(map()) :: :ok
  def put_all(profiles) when is_map(profiles) do
    entries =
      profiles
      |> Enum.map(fn
        {id, profile} when is_map(profile) ->
          {id, payload_entry(raw(id), profile)}

        {id, _other} ->
          {id, payload_entry(raw(id), %{})}
      end)
      |> changed()

    true = :ets.insert(ensure_table(), entries)
    persist(entries)
    :ok
  end

  @doc """
  Fold one feed's `about` message into its entry: the display name, the
  bio and the avatar picture the profile page shows. The store-wide
  about drain already reads every about message, but only the feed's
  own word for itself (or ours about it) arrives here — that is what
  makes this the one source of names.

  The source decides which slot the fields land in: `:own` is the
  feed's own word for itself, `:ours` the identity using this store
  speaking about the feed. Each field the message carries replaces its
  slot; a field it does not carry leaves the slot alone; a field
  carrying `""` clears it — the way a name, bio or picture is taken
  back, the other side's slot then standing for the feed.
  """
  @spec put_about(binary(), map(), :own | :ours) :: :ok
  def put_about(id, fields, source)
      when is_binary(id) and is_map(fields) and source in [:own, :ours] do
    case changed([{id, about_entry(raw(id), fields, source)}]) do
      [{^id, entry} = row] ->
        true = :ets.insert(ensure_table(), row)
        persist([{id, entry}])

      [] ->
        :ok
    end

    :ok
  end

  @doc "The feed's own word for itself — `put_about/3` with `:own` as the source."
  @spec put_about(binary(), map()) :: :ok
  def put_about(id, fields), do: put_about(id, fields, :own)

  @doc """
  Record a feed the store holds an `about` message for — the set the
  rail's suggestion filter ranks against. Kept beside the presentations,
  so a boot arms the filter without walking the store's abouts: the
  ids and the names they belong to share one file and one lifetime.
  """
  @spec put_about_id(binary()) :: :ok
  def put_about_id(id) when is_binary(id) do
    true = :ets.insert(ensure_table(), {{:about_id, id}, true})
    persist([{{:about_id, id}, true}])
    :ok
  end

  @doc "Every feed the store has an about for, as the last session learned them."
  @spec about_ids() :: MapSet.t(binary())
  def about_ids do
    @table
    |> :ets.select([{{{:about_id, :"$1"}, :_}, [], [:"$1"]}])
    |> MapSet.new()
  rescue
    ArgumentError -> MapSet.new()
  end

  @doc "Record the blob revision avatar URLs cache-bust on."
  @spec put_rev(integer()) :: :ok
  def put_rev(rev) when is_integer(rev) do
    unless rev() == rev do
      true = :ets.insert(ensure_table(), {:rev, rev})
      persist([{:rev, rev}])
    end

    :ok
  end

  @doc "One feed's presentation — nil while nothing has resolved it."
  @spec get(binary()) :: profile() | nil
  def get(id) when is_binary(id) do
    case :ets.lookup(@table, id) do
      [{^id, profile}] -> normalize(profile)
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # The stored entry, before resolution: the feed's own word for itself
  # beside ours, and the two pictures — the feed's own about's and the
  # engine payload's — held apart so an avatar we set stands over what
  # the payload says. Entries written before the slots existed carry
  # only the payload's image and the feed's own name and bio; the slots
  # the split added read as nil.
  defp raw(id) when is_binary(id) do
    case :ets.lookup(@table, id) do
      [{^id, entry}] -> entry(entry)
      [] -> entry(%{})
    end
  rescue
    ArgumentError -> entry(%{})
  end

  defp entry(entry) when is_map(entry) do
    %{
      name: Map.get(entry, :name),
      ours_name: Map.get(entry, :ours_name),
      image: Map.get(entry, :image),
      own_image: Map.get(entry, :own_image),
      ours_image: Map.get(entry, :ours_image),
      description: Map.get(entry, :description),
      ours_description: Map.get(entry, :ours_description)
    }
  end

  defp entry(_entry), do: entry(%{})

  # A payload speaks for the window it covers: its image is the answer,
  # so a present key wins even when it is nil — a feed whose avatar went
  # away must lose the stale one. Its name is not the feed's own word for
  # itself, so both name slots (the feed's word and ours) are carried
  # over as they are, as are the about-folded picture slots.
  defp payload_entry(existing, profile) do
    %{existing | image: value(profile, "image") || value(profile, :image)}
  end

  # An about message is the feed's own word for itself (or ours about
  # it), so the fields it carries are the answer — for its source's
  # slot. Fields it does not carry leave their slot as it is: an about
  # that only revises the bio must not take the name or the picture
  # away.
  defp about_entry(existing, fields, source) do
    case source do
      :own ->
        %{
          existing
          | name: written(existing.name, about_name(fields)),
            description: written(existing.description, about_description(fields)),
            own_image: written_image(existing.own_image, fields)
        }

      :ours ->
        %{
          existing
          | ours_name: written(existing.ours_name, about_name(fields)),
            ours_description: written(existing.ours_description, about_description(fields)),
            ours_image: written_image(existing.ours_image, fields)
        }
    end
  end

  # A field the message carries replaces the slot; an empty field
  # clears it — "" is how a name or bio is taken back; a field the
  # message does not carry leaves the slot alone.
  defp written(current, nil), do: current
  defp written(_current, ""), do: nil
  defp written(_current, value), do: value

  # A picture follows the same rule, with one more shape: an about's
  # image is a bare blob ref (`&…sha256`) or the Excon message link
  # (`%{"link" => &…}`), and both read the same ref. `""` or a null
  # clears the picture; anything unreadable does too — a feed whose
  # picture went away must lose the stale one, the same way a payload's
  # nil does.
  defp written_image(current, fields) do
    case image_value(fields) do
      :absent -> current
      {:ref, ref} -> ref
      :clear -> nil
    end
  end

  defp image_value(fields) do
    if Map.has_key?(fields, "image") or Map.has_key?(fields, :image) do
      image_shape(Map.get(fields, "image") || Map.get(fields, :image))
    else
      :absent
    end
  end

  # The shapes a carried image can take: a bare blob ref, the Excon
  # message link, or the take-back — `""`, a null, or anything unreadable.
  defp image_shape(raw) when is_binary(raw), do: image_ref(raw)
  defp image_shape(raw) when is_map(raw), do: image_ref(image_link(raw))
  defp image_shape(_raw), do: :clear

  defp image_ref(ref) when is_binary(ref) and ref != "", do: {:ref, ref}
  defp image_ref(_ref), do: :clear

  defp image_link(%{"link" => link}), do: link
  defp image_link(%{link: link}), do: link
  defp image_link(_), do: nil

  defp about_name(fields), do: value(fields, "name") || value(fields, :name)
  defp about_description(fields), do: value(fields, "description") || value(fields, :description)

  defp value(map, key) when is_map(map) do
    case Map.get(map, key) do
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp value(_map, _key), do: nil

  # What a reader sees: our word for the feed when we have one — the
  # alias this store published, standing until it is taken back — over
  # the feed's own name and bio. The picture answers the same way: the
  # alias picture, the feed's own about's picture, the payload's last.
  # The slots behind this are the writes'; `get/1` is the only shape
  # callers ever read.
  defp normalize(%{} = entry) do
    entry = entry(entry)

    %{
      name: entry.ours_name || entry.name,
      image: entry.ours_image || entry.own_image || entry.image,
      description: entry.ours_description || entry.description
    }
  end

  defp normalize(_entry), do: %{name: nil, image: nil, description: nil}

  @doc "Presentations for the given ids, dropping the unresolved ones."
  @spec take([binary()]) :: profiles()
  def take(ids) when is_list(ids) do
    Enum.reduce(ids, %{}, fn id, acc ->
      case get(id) do
        nil -> acc
        profile -> Map.put(acc, id, profile)
      end
    end)
  end

  @doc """
  Presentations for the given ids in the payload's own shape —
  `%{name, image}` — from the disk read model, for a first paint before
  the engine answers anything.
  """
  @spec payload_profiles([binary()]) :: profiles()
  def payload_profiles(ids) when is_list(ids) do
    ids
    |> take()
    |> Map.new(fn {id, p} -> {id, %{name: p[:name], image: p[:image]}} end)
  end

  @doc """
  Lay the read model's names over a payload's `%{id => %{name, image}}`
  map, keeping each entry's image. The payload's name is replaced, not
  trusted: it speaks for the engine's resolution, which may be a third
  party's label. A feed the read model has not named reads as nameless,
  so `HighWire.Avatar.display_name/2` falls back to the short id.
  """
  @spec with_names(profiles()) :: profiles()
  def with_names(profiles) when is_map(profiles) do
    known = take(Map.keys(profiles))

    Map.new(profiles, fn
      {id, profile} when is_map(profile) ->
        known_name =
          case known do
            %{^id => %{name: name}} -> name
            _ -> nil
          end

        {id, Map.put(profile, :name, known_name)}

      entry ->
        entry
    end)
  end

  @doc """
  The name a feed goes by, through the one resolution every view
  shares (`HighWire.Avatar.display_name/2`): its alias when the store
  has one, the short id when it does not.
  """
  @spec display_name(binary()) :: binary()
  def display_name(id) when is_binary(id), do: Ident.display_name(id, %{id => get(id)})

  @doc "The feed's avatar image ref, or nil for the identicon."
  @spec image(binary()) :: binary() | nil
  def image(id) when is_binary(id), do: get(id)[:image]

  @doc """
  Every avatar image ref the read model holds — the pictures a blob
  prune must keep. `{:error, :unavailable}` when the table cannot be
  read, so a caller never mistakes a missing table for "no avatars".
  """
  @spec avatar_refs() :: {:ok, MapSet.t(binary())} | {:error, :unavailable}
  def avatar_refs do
    refs =
      :ets.foldl(
        fn
          {id, entry}, acc when is_binary(id) ->
            case normalize(entry)[:image] do
              image when is_binary(image) and image != "" -> MapSet.put(acc, image)
              _none -> acc
            end

          _other, acc ->
            acc
        end,
        MapSet.new(),
        @table
      )

    {:ok, refs}
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @doc "The blob revision for cache-busting avatar URLs, or nil."
  @spec rev() :: integer() | nil
  def rev do
    case :ets.lookup(@table, :rev) do
      [{:rev, rev}] -> rev
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # The table is the read; the file is what a later session reads. The
  # write happens in this process, so everything in the file has already
  # been in the table — a page never sees a name the cache does not.
  defp persist([]), do: :ok

  defp persist(rows) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:persist, rows})
    :ok
  end

  # Only the entries a write actually moves. A finalize hands over every
  # feed it shows, and the engine's answer for almost all of them is the
  # image already in the table; writing those through to disk on every
  # pass made the cache the hot path for facts it already held.
  defp changed(entries) do
    Enum.filter(entries, fn {id, entry} -> raw(id) != entry end)
  end

  defp open_store(path) do
    File.mkdir_p!(Path.dirname(path))

    case :dets.open_file(@dets, [
           {:file, String.to_charlist(path)},
           {:type, :set},
           {:keypos, 1},
           {:repair, true},
           {:access, :read_write}
         ]) do
      {:ok, @dets} ->
        load_store()
        true

      {:error, reason} ->
        Logger.warning("profile: cannot open #{inspect(path)}: #{inspect(reason)}")
        false
    end
  rescue
    error ->
      Logger.warning("profile: cannot open #{inspect(path)}: #{Exception.message(error)}")
      false
  end

  # Everything the last session learned, back in the table before any
  # page can read it: this is what lets the first paint carry names and
  # pictures rather than short ids while the about drain walks the store.
  defp load_store do
    :dets.foldl(
      fn
        {id, entry}, acc when is_binary(id) and is_map(entry) ->
          true = :ets.insert(@table, {id, entry})
          acc

        {:rev, rev}, acc when is_integer(rev) ->
          true = :ets.insert(@table, {:rev, rev})
          acc

        {{:about_id, id}, true}, acc when is_binary(id) ->
          true = :ets.insert(@table, {{:about_id, id}, true})
          acc

        _entry, acc ->
          acc
      end,
      :ok,
      @dets
    )
  rescue
    ArgumentError -> :ok
  end

  defp write_store(%{persist: false}, _rows), do: :ok
  defp write_store(_state, []), do: :ok

  defp write_store(_state, rows) do
    :dets.insert(@dets, rows)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close_store do
    _ = :dets.close(@dets)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # The owner creates; everyone else asks it to. Reads and writes stay
  # direct ETS calls, so the read model costs no round trip once the
  # table is there.
  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined -> owner_table()
      _tid -> @table
    end
  end

  defp owner_table do
    case Process.whereis(__MODULE__) do
      nil -> new_table()
      _pid -> GenServer.call(__MODULE__, :create)
    end
  end

  # Only the owner runs this — from its init and its `:create` call. A
  # second caller that lost the race lands on the existing table.
  defp new_table do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    @table
  rescue
    ArgumentError -> @table
  end
end
